import SwiftUI

enum BatchRenameCase: String, CaseIterable, Identifiable {
    case keep = "Keep"
    case lower = "lowercase"
    case upper = "UPPERCASE"
    case title = "Title Case"

    var id: String { rawValue }
}

enum BatchNumberPlacement: String, CaseIterable, Identifiable {
    case suffix = "Suffix"
    case prefix = "Prefix"
    case replaceStem = "Replace name"

    var id: String { rawValue }
}

struct BatchRenameItem: Identifiable, Equatable {
    let entry: Entry
    let targetName: String
    let conflict: String?

    var id: String { entry.id }
    var changed: Bool { targetName != entry.name }

    static func == (lhs: BatchRenameItem, rhs: BatchRenameItem) -> Bool {
        lhs.entry.id == rhs.entry.id && lhs.targetName == rhs.targetName && lhs.conflict == rhs.conflict
    }
}

struct BatchRenamePlan {
    var find = ""
    var replace = ""
    var caseSensitive = false
    var includeExtension = false
    var prefix = ""
    var suffix = ""
    var letterCase: BatchRenameCase = .keep
    var numbering = false
    var startNumber = 1
    var padDigits = 3
    var numberSeparator = "_"
    var numberPlacement: BatchNumberPlacement = .suffix
    var baseName = ""

    func transform(entry: Entry, index: Int) -> String {
        let original = entry.name
        let ext: String
        var stem: String
        if entry.isFolder || includeExtension {
            stem = original
            ext = ""
        } else {
            let ns = original as NSString
            let rawExt = ns.pathExtension
            if rawExt.isEmpty || original.hasPrefix(".") && ns.deletingPathExtension.isEmpty {
                stem = original
                ext = ""
            } else {
                stem = ns.deletingPathExtension
                ext = "." + rawExt
            }
        }

        if !find.isEmpty {
            let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            stem = stem.replacingOccurrences(of: find, with: replace, options: options)
        }

        switch letterCase {
        case .keep: break
        case .lower: stem = stem.lowercased()
        case .upper: stem = stem.uppercased()
        case .title: stem = stem.localizedCapitalized
        }

        if numbering {
            let number = startNumber + index
            let formatted = String(format: "%0*d", max(1, min(padDigits, 6)), number)
            switch numberPlacement {
            case .suffix:
                stem = stem + numberSeparator + formatted
            case .prefix:
                stem = formatted + numberSeparator + stem
            case .replaceStem:
                let base = baseName.isEmpty ? "" : baseName + numberSeparator
                stem = base + formatted
            }
        }

        stem = prefix + stem + suffix
        return (stem + ext).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func preview(for entries: [Entry], allSiblings: [String], windowsSafe: Bool = false) -> (items: [BatchRenameItem], hasConflicts: Bool) {
        let selectedKeys = Set(entries.map { $0.name.lowercased() })
        let untouchedSiblings = Set(allSiblings.map { $0.lowercased() }.filter { !selectedKeys.contains($0) })

        var proposed: [(Entry, String)] = []
        var counts: [String: Int] = [:]
        for (idx, entry) in entries.enumerated() {
            let target = transform(entry: entry, index: idx)
            proposed.append((entry, target))
            counts[target.lowercased(), default: 0] += 1
        }

        var hasConflicts = false
        let items = proposed.map { (entry, target) -> BatchRenameItem in
            var conflict: String?
            if target.isEmpty {
                conflict = "Name cannot be empty."
            } else if (try? safeName(target)) == nil {
                conflict = "Invalid filename characters."
            } else if windowsSafe && (try? Transfer.windowsName(target)) == nil {
                conflict = "Windows does not allow this name."
            } else if (counts[target.lowercased()] ?? 0) > 1 {
                conflict = "Duplicate target name."
            } else if target.lowercased() != entry.name.lowercased() && untouchedSiblings.contains(target.lowercased()) {
                conflict = "Already exists in folder."
            }
            if conflict != nil { hasConflicts = true }
            return BatchRenameItem(entry: entry, targetName: target, conflict: conflict)
        }
        return (items, hasConflicts)
    }
}

enum BatchRenameExecutor {
    // Two-phase collision-free rename so cycles (a -> b, b -> a) and shifts (1 -> 2, 2 -> 3) succeed safely.
    static func execute(_ pairs: [(entry: Entry, target: String)], at location: Location) async throws -> Int {
        let changes = pairs.filter { $0.entry.name != $0.target }
        guard !changes.isEmpty else { return 0 }

        var staged: [(original: Entry, tempName: String, target: String)] = []
        do {
            for item in changes {
                let tempName = ".NX-rename-\(UUID().uuidString)"
                try await FileActions.perform(.rename(item.entry, tempName), at: location)
                staged.append((original: item.entry, tempName: tempName, target: item.target))
            }
            for item in staged {
                let tempEntry = Entry(id: item.tempName, name: item.tempName, isFolder: item.original.isFolder,
                                      bytes: item.original.bytes, date: item.original.date,
                                      placeRole: item.original.placeRole)
                try await FileActions.perform(.rename(tempEntry, item.target), at: location)
            }
            return changes.count
        } catch {
            // Roll back any items still sitting at temporary staging names so nothing is lost.
            for item in staged {
                let tempEntry = Entry(id: item.tempName, name: item.tempName, isFolder: item.original.isFolder,
                                      bytes: item.original.bytes, date: item.original.date,
                                      placeRole: item.original.placeRole)
                _ = try? await FileActions.perform(.rename(tempEntry, item.original.name), at: location)
            }
            throw error
        }
    }
}

struct BatchRenameRequest: Identifiable {
    let id = UUID()
    let entries: [Entry]
    let allSiblings: [String]
    let location: Location
}

struct BatchRenameSheet: View {
    let request: BatchRenameRequest
    let onApply: ([(entry: Entry, target: String)]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var plan = BatchRenamePlan()

    private var isWindowsShare: Bool {
        if case .share = request.location { return true }
        return false
    }

    var body: some View {
        let result = plan.preview(for: request.entries, allSiblings: request.allSiblings, windowsSafe: isWindowsShare)
        let changedCount = result.items.filter(\.changed).count

        NavigationStack {
            Form {
                Section("Find & Replace") {
                    TextField("Find text", text: $plan.find)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("batch-rename-find")
                    TextField("Replace with", text: $plan.replace)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("batch-rename-replace")
                    Toggle("Case sensitive", isOn: $plan.caseSensitive)
                    Toggle("Include file extension", isOn: $plan.includeExtension)
                }

                Section("Prefix, Suffix & Case") {
                    TextField("Prefix", text: $plan.prefix)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Suffix (before extension)", text: $plan.suffix)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Letter case", selection: $plan.letterCase) {
                        ForEach(BatchRenameCase.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                }

                Section("Sequential numbering") {
                    Toggle("Add sequence number", isOn: $plan.numbering)
                    if plan.numbering {
                        Picker("Placement", selection: $plan.numberPlacement) {
                            ForEach(BatchNumberPlacement.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        if plan.numberPlacement == .replaceStem {
                            TextField("Base name (e.g. Part)", text: $plan.baseName)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Stepper("Start at: \(plan.startNumber)", value: $plan.startNumber, in: 0...99999)
                        Picker("Digits", selection: $plan.padDigits) {
                            Text("1 (1, 2)").tag(1)
                            Text("2 (01, 02)").tag(2)
                            Text("3 (001, 002)").tag(3)
                            Text("4 (0001, 0002)").tag(4)
                        }
                        Picker("Separator", selection: $plan.numberSeparator) {
                            Text("Underscore (_)").tag("_")
                            Text("Hyphen (-)").tag("-")
                            Text("Space").tag(" ")
                            Text("None").tag("")
                        }
                    }
                }

                Section("Preview (\(changedCount) of \(result.items.count) changed)") {
                    ForEach(result.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.entry.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .strikethrough(item.changed && item.conflict == nil)
                            HStack(spacing: 4) {
                                Image(systemName: item.conflict != nil ? "exclamationmark.triangle.fill" : (item.changed ? "arrow.right" : "equal"))
                                    .font(.caption2)
                                    .foregroundStyle(item.conflict != nil ? .red : (item.changed ? .teal : .secondary))
                                Text(item.targetName.isEmpty ? "(empty)" : item.targetName)
                                    .font(.callout.weight(item.changed ? .medium : .regular))
                                    .foregroundStyle(item.conflict != nil ? .red : .primary)
                            }
                            if let conflict = item.conflict {
                                Text(conflict).font(.caption2).foregroundStyle(.red)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("Batch rename (\(request.entries.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename") {
                        let pairs = result.items.filter(\.changed).map { (entry: $0.entry, target: $0.targetName) }
                        dismiss()
                        onApply(pairs)
                    }
                    .disabled(result.hasConflicts || changedCount == 0)
                    .accessibilityIdentifier("batch-rename-apply")
                }
            }
        }
    }
}
