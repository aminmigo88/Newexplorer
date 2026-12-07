import SwiftUI

enum PaneCompareStatus: Equatable {
    case onlyLeft
    case onlyRight
    case newerLeft
    case newerRight
    case differentSize
    case identical

    var isDifference: Bool { self != .identical }

    var badge: String {
        switch self {
        case .onlyLeft: return "Only in left"
        case .onlyRight: return "Only in right"
        case .newerLeft: return "Newer in left"
        case .newerRight: return "Newer in right"
        case .differentSize: return "Size differs"
        case .identical: return "Identical"
        }
    }

    var symbol: String {
        switch self {
        case .onlyLeft: return "arrow.right.circle.fill"
        case .onlyRight: return "arrow.left.circle.fill"
        case .newerLeft: return "clock.arrow.circlepath"
        case .newerRight: return "clock.arrow.circlepath"
        case .differentSize: return "exclamationmark.triangle.fill"
        case .identical: return "checkmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .onlyLeft, .newerLeft: return .teal
        case .onlyRight, .newerRight: return .blue
        case .differentSize: return .orange
        case .identical: return .secondary
        }
    }
}

struct PaneDiffItem: Identifiable {
    let id: String
    let name: String
    let left: Entry?
    let right: Entry?
    let status: PaneCompareStatus
}

enum PaneCompare {
    // Two-second tolerance covers FAT / SMB / NTFS timestamp rounding differences.
    static let dateTolerance: TimeInterval = 2.0

    static func diff(left: [Entry], right: [Entry]) -> [PaneDiffItem] {
        var leftByKey: [String: Entry] = [:]
        var rightByKey: [String: Entry] = [:]
        var displayName: [String: String] = [:]

        for entry in left where !entry.isFolder && !entry.name.hasPrefix(".") {
            let key = entry.name.lowercased()
            if leftByKey[key] == nil {
                leftByKey[key] = entry
                displayName[key] = entry.name
            }
        }
        for entry in right where !entry.isFolder && !entry.name.hasPrefix(".") {
            let key = entry.name.lowercased()
            if rightByKey[key] == nil {
                rightByKey[key] = entry
                if displayName[key] == nil { displayName[key] = entry.name }
            }
        }

        let keys = Set(leftByKey.keys).union(rightByKey.keys)
        var items: [PaneDiffItem] = []
        items.reserveCapacity(keys.count)

        for key in keys {
            let l = leftByKey[key]
            let r = rightByKey[key]
            let name = displayName[key] ?? l?.name ?? r?.name ?? key
            let status: PaneCompareStatus
            switch (l, r) {
            case (.some, nil):
                status = .onlyLeft
            case (nil, .some):
                status = .onlyRight
            case let (le?, re?):
                let sizeDiffers = (le.bytes != nil && re.bytes != nil && le.bytes != re.bytes)
                if let ld = le.date, let rd = re.date, abs(ld.timeIntervalSince(rd)) > dateTolerance {
                    status = ld > rd ? .newerLeft : .newerRight
                } else if sizeDiffers {
                    status = .differentSize
                } else {
                    status = .identical
                }
            case (nil, nil):
                continue
            }
            items.append(PaneDiffItem(id: key, name: name, left: l, right: r, status: status))
        }

        func priority(_ s: PaneCompareStatus) -> Int {
            switch s {
            case .onlyLeft: return 0
            case .newerLeft: return 1
            case .onlyRight: return 2
            case .newerRight: return 3
            case .differentSize: return 4
            case .identical: return 5
            }
        }

        return items.sorted { a, b in
            let pa = priority(a.status), pb = priority(b.status)
            if pa != pb { return pa < pb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func entriesToCopyRight(_ items: [PaneDiffItem]) -> [Entry] {
        items.compactMap { item in
            switch item.status {
            case .onlyLeft, .newerLeft, .differentSize:
                return item.left
            default:
                return nil
            }
        }
    }

    static func entriesToCopyLeft(_ items: [PaneDiffItem]) -> [Entry] {
        items.compactMap { item in
            switch item.status {
            case .onlyRight, .newerRight, .differentSize:
                return item.right
            default:
                return nil
            }
        }
    }
}

struct PaneCompareRequest: Identifiable {
    let id = UUID()
    let left: Pane
    let right: Pane
}

struct PaneCompareSheet: View {
    let request: PaneCompareRequest
    @ObservedObject var transfers: TransferCenter
    let onSync: (_ items: [Entry], _ from: Pane, _ to: Pane) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showIdentical = false
    @State private var selectedIDs = Set<String>()
    @State private var items: [PaneDiffItem] = []

    private var leftTitle: String { request.left.location.title }
    private var rightTitle: String { request.right.location.title }
    private var canWriteRight: Bool {
        SendRule.allows(request.right.location, sourceFolder: nil, origin: request.left.location)
    }
    private var canWriteLeft: Bool {
        SendRule.allows(request.left.location, sourceFolder: nil, origin: request.right.location)
    }
    private var visibleItems: [PaneDiffItem] {
        showIdentical ? items : items.filter { $0.status.isDifference }
    }
    private var onlyLeftCount: Int { items.filter { $0.status == .onlyLeft }.count }
    private var onlyRightCount: Int { items.filter { $0.status == .onlyRight }.count }
    private var newerLeftCount: Int { items.filter { $0.status == .newerLeft }.count }
    private var newerRightCount: Int { items.filter { $0.status == .newerRight }.count }
    private var diffSizeCount: Int { items.filter { $0.status == .differentSize }.count }
    private var identicalCount: Int { items.filter { $0.status == .identical }.count }

    private var selectedCopyRight: [Entry] {
        items.compactMap { item in
            guard selectedIDs.contains(item.id) else { return nil }
            switch item.status {
            case .onlyLeft, .newerLeft, .differentSize: return item.left
            default: return nil
            }
        }
    }
    private var selectedCopyLeft: [Entry] {
        items.compactMap { item in
            guard selectedIDs.contains(item.id) else { return nil }
            switch item.status {
            case .onlyRight, .newerRight, .differentSize: return item.right
            default: return nil
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Folders compared") {
                    LabeledContent("Left", value: request.left.location.addressText)
                    LabeledContent("Right", value: request.right.location.addressText)
                    HStack(spacing: 12) {
                        summaryPill("Left only", count: onlyLeftCount, color: .teal)
                        summaryPill("Newer L", count: newerLeftCount, color: .teal)
                        summaryPill("Right only", count: onlyRightCount, color: .blue)
                        summaryPill("Newer R", count: newerRightCount, color: .blue)
                    }
                    .padding(.vertical, 2)
                    if diffSizeCount > 0 {
                        Label("\(diffSizeCount) \(diffSizeCount == 1 ? "file has" : "files have") different sizes with matching timestamps", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Toggle("Show \(identicalCount) identical \(identicalCount == 1 ? "file" : "files")", isOn: $showIdentical)
                }

                if canWriteRight || canWriteLeft {
                    Section("Quick sync") {
                        let missingAndNewerRight = PaneCompare.entriesToCopyRight(items.filter { $0.status == .onlyLeft || $0.status == .newerLeft })
                        let missingAndNewerLeft = PaneCompare.entriesToCopyLeft(items.filter { $0.status == .onlyRight || $0.status == .newerRight })
                        if canWriteRight {
                            Button {
                                sync(missingAndNewerRight, from: request.left, to: request.right)
                            } label: {
                                Label("Copy missing & newer → \(rightTitle) (\(missingAndNewerRight.count))", systemImage: "arrow.right.doc.on.clipboard")
                            }
                            .disabled(missingAndNewerRight.isEmpty || transfers.running)
                            .accessibilityIdentifier("compare-sync-right")
                        }
                        if canWriteLeft {
                            Button {
                                sync(missingAndNewerLeft, from: request.right, to: request.left)
                            } label: {
                                Label("Copy missing & newer ← \(leftTitle) (\(missingAndNewerLeft.count))", systemImage: "arrow.left.arrow.right")
                            }
                            .disabled(missingAndNewerLeft.isEmpty || transfers.running)
                            .accessibilityIdentifier("compare-sync-left")
                        }
                    }
                }

                Section(showIdentical ? "All files (\(visibleItems.count))" : "Differences (\(visibleItems.count))") {
                    if visibleItems.isEmpty {
                        Text(items.isEmpty ? "No files in either folder." : "Both folders match — no file differences found.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(visibleItems) { item in
                        Button {
                            guard item.status.isDifference else { return }
                            if !selectedIDs.insert(item.id).inserted { selectedIDs.remove(item.id) }
                        } label: {
                            HStack(spacing: 10) {
                                if item.status.isDifference {
                                    Image(systemName: selectedIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selectedIDs.contains(item.id) ? Color.teal : .secondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name).foregroundStyle(.primary).lineLimit(2)
                                    HStack(spacing: 6) {
                                        Label(item.status.badge, systemImage: item.status.symbol)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(item.status.color)
                                        if let detail = sizeDetail(item) {
                                            Text("· " + detail).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Compare & Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !selectedIDs.isEmpty && (canWriteRight || canWriteLeft) {
                    HStack(spacing: 10) {
                        if canWriteRight && !selectedCopyRight.isEmpty {
                            Button {
                                sync(selectedCopyRight, from: request.left, to: request.right)
                            } label: {
                                Label("Copy \(selectedCopyRight.count) → Right", systemImage: "arrow.right")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(transfers.running)
                        }
                        if canWriteLeft && !selectedCopyLeft.isEmpty {
                            Button {
                                sync(selectedCopyLeft, from: request.right, to: request.left)
                            } label: {
                                Label("Copy \(selectedCopyLeft.count) → Left", systemImage: "arrow.left")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.blue)
                            .disabled(transfers.running)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
            .onAppear {
                items = PaneCompare.diff(left: request.left.rows, right: request.right.rows)
                selectedIDs = Set(items.filter { $0.status.isDifference }.map(\.id))
            }
        }
    }

    private func summaryPill(_ label: String, count: Int, color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(count)").font(.headline.monospacedDigit()).foregroundStyle(count > 0 ? color : .secondary)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func sizeDetail(_ item: PaneDiffItem) -> String? {
        let fmt: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch (item.left?.bytes, item.right?.bytes) {
        case let (l?, r?) where l != r: return "L \(fmt(l)) / R \(fmt(r))"
        case let (l?, nil): return fmt(l)
        case let (nil, r?): return fmt(r)
        case let (l?, _): return fmt(l)
        default: return nil
        }
    }

    private func sync(_ entries: [Entry], from source: Pane, to destination: Pane) {
        guard !entries.isEmpty else { return }
        dismiss()
        onSync(entries, source, destination)
    }
}
