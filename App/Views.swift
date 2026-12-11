import SwiftUI
import UIKit
import Photos

struct ConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var saved = SavedShares.shared
    @ObservedObject private var smbSettings = SMBSettings.shared
    @StateObject private var finder = DeviceFinder()
    @State private var host: String
    @State private var share: String
    @State private var user: String
    @State private var password = ""
    @State private var remember = true
    @State private var error: String?
    @State private var busy = false
    @State private var listing = false
    @State private var shares: [String] = []
    @State private var picked: FoundDevice?
    @State private var attempt: Task<Void, Never>?
    @State private var listTask: Task<Void, Never>?
    let connected: (Share) -> Void

    init(prefill: SavedShare? = nil, connected: @escaping (Share) -> Void) {
        _host = State(initialValue: prefill?.host ?? "")
        _share = State(initialValue: prefill?.share ?? "")
        _user = State(initialValue: prefill?.user ?? "")
        self.connected = connected
    }

    var body: some View {
        NavigationStack {
            Form {
                if !saved.all.isEmpty {
                    Section {
                        ForEach(saved.all) { item in
                            Button { open(item) } label: {
                                Label(item.title, systemImage: "externaldrive.connected.to.line.below")
                            }.disabled(busy)
                        }
                        .onDelete { offsets in
                            for item in offsets.map({ saved.all[$0] }) { saved.forget(item) }
                        }
                    } header: { Text("Saved shares") } footer: { Text("Swipe left to forget a share and its password.") }
                }
                Section {
                    TextField("Computer name or IP address", text: $host)
                    Button { if finder.running { finder.stop() } else { finder.start() } } label: {
                        HStack {
                            Label(finder.running ? "Finding devices…" : "Find devices", systemImage: "dot.radiowaves.left.and.right")
                            if finder.running { Spacer(); ProgressView() }
                        }
                    }.accessibilityIdentifier("find-devices")
                    ForEach(finder.devices) { device in
                        Button { host = device.host; picked = device } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(device.name ?? device.host)
                                    Text(device.name == nil ? device.kind : device.host + " · " + device.kind)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if host == device.host { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    if let note = finder.note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                    TextField("Shared folder name", text: $share)
                } header: { Text("Windows file sharing") } footer: {
                    Text("Find devices looks on this Wi-Fi for Macs and NAS drives that announce file sharing, and for computers that accept it on port 445. A PC whose firewall blocks file sharing won’t appear.")
                }
                Section {
                    TextField("Windows username", text: $user).textContentType(.username)
                    SecureField("Password", text: $password).textContentType(.password)
                    Button { listShares() } label: {
                        HStack {
                            Text("Show shared folders")
                            if listing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy || listing || host.isEmpty || user.isEmpty)
                    .accessibilityIdentifier("list-shares")
                    ForEach(shares, id: \.self) { name in
                        Button { share = name } label: {
                            HStack {
                                Label(name, systemImage: "folder")
                                Spacer()
                                if share == name { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    Toggle("Remember this share", isOn: $remember)
                } footer: {
                    Text("Use the account password for the shared folder. Your Windows Hello PIN is for signing in on the laptop. A remembered password is kept in this iPhone’s Keychain.")
                }
                Section {
                    Picker("Transfer engine", selection: $smbSettings.engine) {
                        ForEach(SMBEngine.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .accessibilityIdentifier("smb-engine-picker")
                } header: { Text("Transfer speed") } footer: {
                    Text(smbSettings.engine.detail)
                }
                if let error { Text(error).foregroundStyle(.red) }
                Button { connect() } label: { if busy { ProgressView() } else { Text("Connect") } }
                    .disabled(busy || host.isEmpty || share.isEmpty || user.isEmpty)
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle("Windows share")
            // Cancel and swipe-down work even while connecting; the attempt is dropped.
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { attempt?.cancel(); listTask?.cancel(); dismiss() } } }
        }
        .onDisappear { finder.stop(); attempt?.cancel(); listTask?.cancel() }
    }

    // A saved share connects at once when its password is in the Keychain; otherwise it fills the form.
    private func open(_ item: SavedShare) {
        guard let stored = saved.password(for: item) else {
            host = item.host
            share = item.share
            user = item.user
            password = ""
            error = "Enter the password for \(item.title)."
            return
        }
        connect(host: item.host, share: item.share, user: item.user, password: stored, remembering: false, name: item.name)
    }
    private func connect() {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        connect(host: address, share: share.trimmingCharacters(in: .whitespacesAndNewlines),
                user: user, password: password, remembering: remember, name: picked?.host == address ? picked?.name : nil)
    }
    private func connect(host: String, share: String, user: String, password: String, remembering: Bool, name: String?) {
        busy = true
        error = nil
        attempt = Task {
            defer { busy = false }
            do {
                let server = try Share(host: host, share: share, user: user, password: password)
                try await Share.checkAnswering(server.host)
                try Task.checkCancellation()
                try await server.backend.connect(share: server.name)
                // Addresses show the PC's name; a PC reached by IP address is asked for it.
                var known = name
                if known == nil, LocalNetwork.isAddress(host) { known = await LocalNetwork.netbiosName(host) }
                // Cancel closed the sheet while this was connecting: drop the connection.
                guard !Task.isCancelled else {
                    try? await server.backend.disconnect()
                    return
                }
                server.displayName = known ?? host
                if remembering { saved.remember(SavedShare(host: host, share: server.name, user: user, name: known), password: password) }
                finder.stop()
                connected(server)
                dismiss()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
    private func listShares() {
        listTask?.cancel()
        listing = true
        error = nil
        let host = self.host.trimmingCharacters(in: .whitespacesAndNewlines), user = self.user, password = self.password
        listTask = Task {
            defer { listing = false }
            do {
                let found = try await Share.list(host: host, user: user, password: password)
                guard !Task.isCancelled else { return }
                shares = found
                if shares.isEmpty { error = "No shared folders were found on \(host)." }
                else if shares.count == 1 { share = shares[0] }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

struct Receiving: Identifiable {
    let id = UUID()
    var urls: [URL]
}

struct SaveChoice: Identifiable {
    let id = UUID()
    let title: String
    let symbol: String
    let location: Location
}

struct IncomingPreview: Identifiable {
    let id = UUID()
    let request: ViewerRequest
    let inboxURLs: [URL]
}

struct ReportSession: Identifiable {
    let id = UUID()
    let title: String
    let roots: [ScanRoot]
    var missingTopLevelTitle: String? = nil
    let initial: ScanReport
}

// Asked when another app hands files to Newexplorer: preview right away or choose where to save them.
struct SaveToView: View {
    let urls: [URL]
    let choices: [SaveChoice]
    @ObservedObject var transfers: TransferCenter
    var preview: (() -> Void)? = nil
    var browseArchive: (() -> Void)? = nil
    let save: (Location) -> Void
    let cancel: () -> Void
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(urls, id: \.self) { url in
                        Label(url.lastPathComponent, systemImage: FileIcon.symbol(for: url.lastPathComponent, isFolder: url.hasDirectoryPath))
                    }
                }
                if preview != nil || browseArchive != nil {
                    Section {
                        if let preview {
                            Button(action: preview) {
                                Label(urls.count == 1 ? "Preview now" : "Preview files", systemImage: "eye")
                            }.accessibilityIdentifier("incoming-preview")
                        }
                        if let browseArchive {
                            Button(action: browseArchive) {
                                Label("Browse archive", systemImage: "archivebox")
                            }.accessibilityIdentifier("incoming-browse-archive")
                        }
                    } footer: {
                        Text("Opens without saving a copy to a folder first.")
                    }
                }
                Section {
                    ForEach(choices) { choice in
                        Button { save(choice.location) } label: { Label(choice.title, systemImage: choice.symbol) }
                    }
                } header: { Text("Save to") } footer: {
                    if transfers.running { Text("This copy will join the queue.") }
                }
            }
            .navigationTitle(urls.count == 1 ? "Open or save file" : "Open or save \(urls.count) files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        }
        .interactiveDismissDisabled()
    }
}

struct PhotoThumbnail: View {
    let id: String
    var name: String = ""
    var side: CGFloat = Thumbnail.rowSide
    @State private var picture: UIImage?
    @State private var isVideo = false
    @State private var request = PHInvalidImageRequestID

    private var style: FileTypeStyle {
        if isVideo {
            if !name.isEmpty {
                let inferred = FileIcon.style(for: name, isFolder: false)
                if inferred.badgeSymbol == "play.fill" { return inferred }
            }
            return FileTypeStyle(symbol: "film.fill", badgeSymbol: "play.fill", tag: "VID", color: .purple)
        }
        if !name.isEmpty {
            let inferred = FileIcon.style(for: name, isFolder: false)
            if inferred.badgeSymbol == "play.fill" || inferred.badgeSymbol == "photo.fill" {
                return inferred
            }
        }
        return FileTypeStyle(symbol: "photo.fill", badgeSymbol: "photo.fill", tag: "IMG", color: .blue)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let picture {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFill()
                    .frame(width: side, height: side)
                    .clipShape(Thumbnail.shape(side))
                    .transition(.opacity)
                PreviewTypeBadge(symbol: style.badgeSymbol, color: style.color)
                    .offset(x: -PreviewTypeBadge.inset(side: side), y: -PreviewTypeBadge.inset(side: side))
            } else {
                FileTypeIconView(style: style, isFolder: false, side: side)
            }
        }
        .frame(width: side, height: side)
        .animation(.easeOut(duration: 0.2), value: picture != nil)
        .task(id: id) {
            if request != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(request)
                request = PHInvalidImageRequestID
            }
            picture = nil
            isVideo = false
            let assetID = id
            let asset = await Task.detached(priority: .utility) {
                PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject
            }.value
            guard !Task.isCancelled, let asset else { return }
            isVideo = asset.mediaType == .video
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.isNetworkAccessAllowed = true
            request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side * 3, height: side * 3),
                                                            contentMode: .aspectFill, options: options) { image, _ in
                guard let image else { return }
                DispatchQueue.main.async {
                    if id == assetID { picture = image }
                }
            }
        }
        .onDisappear {
            if request != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(request)
                request = PHInvalidImageRequestID
            }
        }
    }
}

struct ReportView: View {
    let session: ReportSession
    @ObservedObject var otherPane: Pane
    @ObservedObject var transfers: TransferCenter
    let onChanged: @MainActor () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var report: ScanReport
    @State private var selectedFiles = Set<String>()
    @State private var selectedFolders = Set<String>()
    @State private var confirmingDelete = false
    @State private var busy = false
    @State private var error: String?
    @State private var viewing: ViewerRequest?
    @State private var viewerOutcome: ViewerOutcome?

    init(session: ReportSession, otherPane: Pane, transfers: TransferCenter, onChanged: @escaping @MainActor () async -> Void) {
        self.session = session
        _otherPane = ObservedObject(wrappedValue: otherPane)
        _transfers = ObservedObject(wrappedValue: transfers)
        self.onChanged = onChanged
        _report = State(initialValue: session.initial)
    }

    private var totalSelected: Int { selectedFiles.count + selectedFolders.count }
    private var selectedBytes: Int64 { report.selectedBytes(for: selectedFiles) }

    private var deleteTitle: String {
        if totalSelected == 1 {
            if let only = selectedFiles.first { return "Delete “\((only as NSString).lastPathComponent)”?" }
            if let folder = selectedFolders.first { return "Remove empty folder “\((folder as NSString).lastPathComponent)”?" }
        }
        return "Delete \(totalSelected) selected items?"
    }

    private var deleteMessage: String {
        var parts: [String] = []
        if !selectedFiles.isEmpty {
            let sizeText = ByteCountFormatter.string(fromByteCount: selectedBytes, countStyle: .file)
            parts.append("\(selectedFiles.count) \(selectedFiles.count == 1 ? "file" : "files") (\(sizeText))")
        }
        if !selectedFolders.isEmpty {
            parts.append("\(selectedFolders.count) empty \(selectedFolders.count == 1 ? "folder" : "folders")")
        }
        var text = "Permanently removes " + parts.joined(separator: " and ") + ". This cannot be undone."
        let allSelectedGroups = report.fullySelectedGroupCount(for: selectedFiles)
        if allSelectedGroups > 0 {
            text += " Warning: every copy is selected in \(allSelectedGroups) duplicate \(allSelectedGroups == 1 ? "group" : "groups"), so no copy will remain there."
        }
        return text
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Size of extra copies", value: ByteCountFormatter.string(fromByteCount: report.reclaimable, countStyle: .file))
                    if let missing = session.missingTopLevelTitle {
                        Text("Open the top of \(missing) in the browser to include Downloads and top-level folders too.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if report.notDownloaded > 0 {
                        Text("\(report.notDownloaded.formatted()) iCloud \(report.notDownloaded == 1 ? "item" : "items") not downloaded on this iPhone \(report.notDownloaded == 1 ? "was" : "were") skipped.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if report.skipped > 0 {
                        Text("\(report.skipped.formatted()) \(report.skipped == 1 ? "item" : "items") could not be checked.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    let extras = report.recommendedExtraCopies()
                    if !extras.isEmpty {
                        Button {
                            selectedFiles.formUnion(extras)
                        } label: {
                            Label("Select extra copies (\(extras.count))", systemImage: "checkmark.circle")
                        }.accessibilityIdentifier("report-select-extras")
                    }
                    if !report.emptyFolders.isEmpty {
                        Button {
                            selectedFolders.formUnion(report.emptyFolders)
                        } label: {
                            Label("Select all empty folders (\(report.emptyFolders.count))", systemImage: "folder.badge.minus")
                        }.accessibilityIdentifier("report-select-empty")
                    }
                    if totalSelected > 0 {
                        Button("Clear selection", systemImage: "xmark.circle") {
                            selectedFiles.removeAll()
                            selectedFolders.removeAll()
                        }
                    }
                }

                Section {
                    if report.groups.isEmpty {
                        Text("No duplicate files found.").foregroundStyle(.secondary)
                    }
                    ForEach(report.groups.indices, id: \.self) { index in
                        let group = report.groups[index]
                        let each = index < report.groupSizes.count ? report.groupSizes[index] : 0
                        let picked = group.filter { selectedFiles.contains($0) }.count
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(each > 0
                                     ? "\(group.count) copies · \(ByteCountFormatter.string(fromByteCount: each, countStyle: .file)) each"
                                     : "\(group.count) copies")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                if picked == group.count {
                                    Text("All copies selected")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.orange)
                                } else if picked > 0 {
                                    Text("\(picked) selected · \(group.count - picked) kept")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            ForEach(group, id: \.self) { path in
                                HStack(spacing: 10) {
                                    Button { toggleFile(path) } label: {
                                        Image(systemName: selectedFiles.contains(path) ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(selectedFiles.contains(path) ? Color.teal : .secondary)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Select \(path)")
                                    Button { openPreview(path) } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: FileIcon.symbol(for: (path as NSString).lastPathComponent, isFolder: false))
                                                .foregroundStyle(.secondary)
                                            Text(path).font(.callout).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                            Spacer()
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                }
                            }
                        }.padding(.vertical, 2)
                    }
                } header: { Text("Identical file contents") } footer: {
                    if !report.groups.isEmpty {
                        Text("Tick the copies to remove (or tap Select extra copies above to keep one copy per group), then tap Delete selected below. Tap a file name to preview it.")
                    }
                }

                Section {
                    if report.largestFiles.isEmpty {
                        Text("No files found.").foregroundStyle(.secondary)
                    }
                    ForEach(report.largestFiles) { item in
                        HStack(spacing: 10) {
                            Button { toggleFile(item.path) } label: {
                                Image(systemName: selectedFiles.contains(item.path) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selectedFiles.contains(item.path) ? Color.teal : .secondary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Select \(item.path)")
                            Button { openPreview(item.path) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: FileIcon.symbol(for: (item.path as NSString).lastPathComponent, isFolder: false))
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.path).font(.callout).foregroundStyle(.primary).lineLimit(2)
                                        Text(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                } header: { Text("Largest files") }

                Section("Empty folders") {
                    if report.emptyFolders.isEmpty {
                        Text("No empty folders found.").foregroundStyle(.secondary)
                    }
                    ForEach(report.emptyFolders, id: \.self) { folder in
                        Button { toggleFolder(folder) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selectedFolders.contains(folder) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selectedFolders.contains(folder) ? Color.teal : .secondary)
                                Label(folder, systemImage: "folder").font(.callout).foregroundStyle(.primary)
                                Spacer()
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Select empty folder \(folder)")
                    }
                }
            }
            .disabled(busy)
            .navigationTitle("Storage review · \(session.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if busy {
                    ToolbarItem(placement: .cancellationAction) { ProgressView() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(busy)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if totalSelected > 0 {
                    VStack(spacing: 8) {
                        HStack {
                            let sizeNote = selectedFiles.isEmpty ? "" : " · " + ByteCountFormatter.string(fromByteCount: selectedBytes, countStyle: .file)
                            Text("\(totalSelected) selected\(sizeNote)")
                                .font(.footnote.weight(.medium))
                            Spacer()
                            Button("Clear") {
                                selectedFiles.removeAll()
                                selectedFolders.removeAll()
                            }
                            .font(.footnote)
                            .disabled(busy)
                        }
                        Button(role: .destructive) {
                            confirmingDelete = true
                        } label: {
                            Label("Delete \(totalSelected) selected…", systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                        .disabled(busy)
                        .accessibilityIdentifier("report-delete-selected")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
            }
        }
        .confirmationDialog(deleteTitle, isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete \(totalSelected) \(totalSelected == 1 ? "item" : "items")", role: .destructive) {
                performBatchDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteMessage)
        }
        .alert("Storage review", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .fullScreenCover(item: $viewing, onDismiss: {
            if viewerOutcome?.downloaded == true || viewerOutcome?.modified == true {
                refreshReport()
            }
            viewerOutcome = nil
        }) { request in
            ViewerView(request: request, other: otherPane, transfers: transfers)
        }
    }

    private func toggleFile(_ path: String) {
        if !selectedFiles.insert(path).inserted { selectedFiles.remove(path) }
    }

    private func toggleFolder(_ path: String) {
        if !selectedFolders.insert(path).inserted { selectedFolders.remove(path) }
    }

    @MainActor private func openPreview(_ displayPath: String) {
        do {
            let resolved = try report.resolve(displayPath, in: session.roots)
            if ArchiveTools.isBrowsable(resolved.target.lastPathComponent) {
                error = "Close Storage review to browse inside “\(resolved.target.lastPathComponent)”."
                return
            }
            let parent = resolved.target.deletingLastPathComponent()
            let info = try? resolved.target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let entry = Entry(id: resolved.target.lastPathComponent, name: resolved.target.lastPathComponent, isFolder: false,
                              bytes: info?.fileSize.map { Int64($0) }, date: info?.contentModificationDate)
            let outcome = ViewerOutcome()
            viewerOutcome = outcome
            viewing = ViewerRequest(items: [entry], start: 0, source: .folder(resolved.grant, parent), outcome: outcome)
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func refreshReport() {
        guard !busy else { return }
        busy = true
        let roots = session.roots
        Task {
            defer { busy = false }
            do {
                let updated = try await Task.detached {
                    try ScanReport.scan(roots)
                }.value
                applyUpdatedReport(updated)
                await onChanged()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @MainActor private func performBatchDelete() {
        guard !busy, totalSelected > 0 else { return }
        busy = true
        let filesToDelete = selectedFiles
        let foldersToDelete = selectedFolders
        let roots = session.roots
        let currentReport = report
        Task {
            defer { busy = false }
            do {
                let (outcome, updated) = try await Task.detached {
                    let result = currentReport.deleteSelection(files: filesToDelete, emptyFolders: foldersToDelete, in: roots)
                    let rescanned = try ScanReport.scan(roots)
                    return (result, rescanned)
                }.value
                applyUpdatedReport(updated)
                if !outcome.failures.isEmpty {
                    let shown = outcome.failures.prefix(3).joined(separator: "\n")
                    let more = outcome.failures.count > 3 ? "\n…and \(outcome.failures.count - 3) more." : ""
                    self.error = shown + more
                }
                await onChanged()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @MainActor private func applyUpdatedReport(_ updated: ScanReport) {
        report = updated
        selectedFiles.formIntersection(updated.fileSizes.keys)
        selectedFolders.formIntersection(updated.emptyFolders)
    }
}


// A writable SMB folder is required; this measures the actual SMB path, not Wi-Fi PHY rate.
struct ShareSpeedRequest: Identifiable {
    let id = UUID()
    let server: Share
    let path: String
}

struct ShareSpeedSheet: View {
    let request: ShareSpeedRequest
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var smbSettings = SMBSettings.shared
    @State private var size = 32
    @State private var compareReadSizes = false
    @State private var running = false
    @State private var meter = TransferMeter()
    @State private var phase = ""
    @State private var error: String?
    @State private var lanTask: Task<Void, Never>?
    @State private var lanResult = ""
    @State private var result: Transfer.BenchmarkResult?
    @State private var cancelling = false
    @State private var copiedReport = false

    nonisolated static func formattedReport(computer: String, folder: String, sizeMiB: Int,
                                            result: Transfer.BenchmarkResult?, lanResult: String,
                                            version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) -> String {
        var lines: [String] = []
        let ver = (version?.isEmpty == false) ? " v\(version!)" : ""
        lines.append("NewExplorer\(ver) SMB Speed Report")
        lines.append("Share: \(computer)/\(folder) (\(sizeMiB) MiB)")
        if let result {
            lines.append("Engine: \(result.engine.title)")
            lines.append(String(format: "iPhone → Windows: %@ (%.2f s)",
                                TransferRate.speedText(result.uploadRate), result.uploadSeconds))
            for (index, sample) in result.reads.enumerated() {
                let title = result.reads.count == 1 ? "Windows → iPhone" : "Download \(index + 1) (\(sample.size.rawValue))"
                let rate = Double(result.bytes) / max(sample.seconds, 0.001)
                lines.append(String(format: "%@: %@ (%.2f s)", title, TransferRate.speedText(rate), sample.seconds))
            }
            lines.append("Integrity: SHA-256 verified, temporary file removed")
            if !result.diagnostics.isEmpty {
                lines.append("")
                lines.append("Request timings:")
                lines.append(result.diagnostics)
            }
        }
        let trimmedLan = lanResult.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLan.isEmpty {
            lines.append("")
            lines.append("Raw LAN comparison:")
            lines.append(trimmedLan)
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connected share") {
                    LabeledContent("Computer", value: request.server.displayName)
                    LabeledContent("Folder", value: request.server.name + request.path)
                }
                Section {
                    Picker("SMB engine", selection: $smbSettings.engine) {
                        ForEach(SMBEngine.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .disabled(running || lanTask != nil)
                    .accessibilityIdentifier("speed-smb-engine-picker")
                    Text(smbSettings.engine.detail)
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("Test size", selection: $size) {
                        ForEach([16, 32, 64, 128], id: \.self) { Text("\($0) MiB").tag($0) }
                    }.disabled(running || lanTask != nil)
                    Toggle("Compare SMB read sizes", isOn: $compareReadSizes)
                        .disabled(running || lanTask != nil)
                    if compareReadSizes {
                        Text("Downloads the same file four times, twice per request size. Each pass verifies the data.").font(.footnote)
                    }
                    Text("Uploads and downloads random data through the existing SMB connection. Requires write access and temporarily uses this much space on Windows and twice as much on iPhone.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Raw LAN comparison") {
                    Text("Run py -3 Scripts/lan_peer.py on the Windows computer. Allow TCP 49729 on your private LAN.").font(.footnote)
                    if lanTask != nil {
                        Button("Cancel LAN test") { lanTask?.cancel() }
                    } else {
                        Button("Test LAN connection") {
                            lanResult = ""
                            let testSize = size
                            let wake = ScreenWakeLock.shared.acquire()
                            lanTask = Task {
                                defer {
                                    ScreenWakeLock.shared.release(wake)
                                    lanTask = nil
                                }
                                do { lanResult = try await LANBenchmark.measure(host: request.server.host, mib: testSize) }
                                catch { lanResult = Task.isCancelled ? "Cancelled" : error.localizedDescription }
                            }
                        }.disabled(running || lanTask != nil)
                    }
                    if !lanResult.isEmpty { Text(lanResult).textSelection(.enabled) }
                }
                if running {
                    Section {
                        Text(cancelling ? "Cancelling and cleaning up…" : phase)
                        TimelineView(.periodic(from: .now, by: 0.3)) { _ in
                            ProgressView(value: min(1, Double(meter.bytes) / Double(Int64(size) * (compareReadSizes ? 5 : 2) * 1024 * 1024)))
                        }
                        Button("Cancel test", role: .destructive) {
                            cancelling = true
                            meter.cancel()
                        }.disabled(cancelling)
                    }
                }
                if let result {
                    Section("Measured SMB throughput · \(result.engine.title)") {
                        metric("iPhone → Windows", rate: result.uploadRate, seconds: result.uploadSeconds)
                        ForEach(result.reads.indices, id: \.self) { index in
                            let sample = result.reads[index]
                            let title = result.reads.count == 1 ? "Windows → iPhone" : "Download \(index + 1) · \(sample.size.rawValue)"
                            metric(title, rate: Double(result.bytes) / max(sample.seconds, 0.001), seconds: sample.seconds)
                        }
                        Label("SHA-256 verified · temporary file removed", systemImage: "checkmark.shield")
                            .foregroundStyle(.green).font(.footnote)
                    }
                    Section("Request timings") { Text(result.diagnostics).font(.footnote).textSelection(.enabled) }
                    Section("Interpretation") {
                        Text("This includes SMB, both devices' storage/cache and network overhead. Compare each direction with a separate local LAN speed test to distinguish an SMB bottleneck from Wi-Fi or Ethernet. It is not an internet speed test.")
                            .font(.footnote)
                    }
                }
                if result != nil || !lanResult.isEmpty {
                    Section {
                        Button {
                            UIPasteboard.general.string = Self.formattedReport(
                                computer: request.server.displayName,
                                folder: request.server.name + request.path,
                                sizeMiB: size,
                                result: result,
                                lanResult: lanResult
                            )
                            copiedReport = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                copiedReport = false
                            }
                        } label: {
                            Label(copiedReport ? "Report copied" : "Copy report",
                                  systemImage: copiedReport ? "checkmark" : "doc.on.doc")
                        }
                        .accessibilityIdentifier("speed-copy-report")
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.red).font(.callout) } }
                if !running && lanTask == nil {
                    Section { Button("Start speed test", systemImage: "speedometer") { start() } }
                }
            }
            .navigationTitle("SMB speed test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(running || lanTask != nil) } }
        }
        .interactiveDismissDisabled(running || lanTask != nil)
    }

    private func metric(_ title: String, rate: Double, seconds: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            Text(TransferRate.speedText(rate)).font(.title3.bold()).monospacedDigit()
            Text(String(format: "%.2f seconds", seconds)).font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    private func start() {
        guard !running else { return }
        result = nil
        error = nil
        cancelling = false
        running = true
        meter = TransferMeter()
        let current = meter
        let bytes = Int64(size) * 1024 * 1024
        let wake = ScreenWakeLock.shared.acquire()
        Task {
            defer {
                ScreenWakeLock.shared.release(wake)
                running = false
                cancelling = false
            }
            do {
                result = try await Transfer.benchmark(server: request.server, path: request.path, bytes: bytes, meter: current, compareReadSizes: compareReadSizes) { phase = $0 }
            } catch is CancellationError {
                self.error = "Test cancelled."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}


// Editing a saved name never changes the actual folder or its access grant.
struct FolderAliasSheet: View {
    let session: FolderAliasSession
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var name = ""
    @State private var examples: [String] = []
    @FocusState private var focused: Bool
    private var request: FolderAliasRequest { session.requests[index] }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    RenameNameField(prompt: "Folder display name", name: $name)
                        .focused($focused)
                        .accessibilityIdentifier("alias-editor-name")
                } header: {
                    Text("Display name")
                } footer: {
                    Text("Only changes the name in NewExplorer. Files, folders and permissions stay unchanged.")
                }
                Section("Selected folder") {
                    LabeledContent("Original name", value: request.original)
                    LabeledContent("Location", value: request.place.title)
                    if !examples.isEmpty {
                        Text("Contains: " + examples.joined(separator: ", ")).font(.callout)
                    }
                    if request.suggested {
                        Text("iOS did not supply an identifiable app name. Give this folder a friendly name, or keep its current name.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if session.requests.count > 1 {
                        Text("Folder \(index + 1) of \(session.requests.count)").font(.caption)
                    }
                }
            }
            .navigationTitle(request.suggested ? "Name folder shortcut" : "Rename shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(request.suggested ? "Keep name" : "Cancel") { advance() }
                        .accessibilityIdentifier("alias-keep-name")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let cleaned = RenameNameField.sanitized(name)
                        guard !cleaned.isEmpty else { return }
                        Places.shared.rename(id: request.id, in: request.place, to: cleaned)
                        advance()
                    }.disabled(RenameNameField.sanitized(name).isEmpty)
                    .accessibilityIdentifier("alias-save")
                }
            }
        }
        .task(id: request.id) {
            let current = request
            name = current.name
            examples = []
            focused = true
            guard let grant = Places.shared.folderGrant(id: current.id, in: current.place) else { return }
            let url = grant.url
            let result = await Task.detached { () -> [String] in
                (try? withExtendedLifetime(grant) {
                    try Files.read(url) { folder in
                        guard let listing = Files.fm.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return [String]() }
                        var names: [String] = []
                        for case let item as URL in listing {
                            names.append(item.lastPathComponent)
                            if names.count == 3 { break }
                        }
                        return names
                    }
                }) ?? []
            }.value
            if !Task.isCancelled, request.id == current.id { examples = result }
        }
        .presentationDetents([.large])
    }

    private func advance() {
        if index + 1 < session.requests.count {
            index += 1
            name = request.name
            examples = []
        } else { dismiss() }
    }
}

private struct RenameNameField: View {
    let prompt: String
    @Binding var name: String

    static func sanitized(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        TextField(prompt, text: $name, axis: .vertical)
            .font(.title2)
            .lineLimit(1...5)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onChange(of: name) { _, updated in
                if updated.contains("\n") || updated.contains("\r") {
                    name = updated.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
                }
            }
    }
}

struct ItemRenameSheet: View {
    @State private var name: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    let save: (String) -> Void

    init(name: String, save: @escaping (String) -> Void) {
        _name = State(initialValue: name)
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                RenameNameField(prompt: "Name", name: $name)
                    .focused($focused)
                    .accessibilityIdentifier("item-rename-name")
            }
            .navigationTitle("Rename")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let cleaned = RenameNameField.sanitized(name)
                        guard !cleaned.isEmpty else { return }
                        dismiss()
                        save(cleaned)
                    }
                    .disabled(RenameNameField.sanitized(name).isEmpty)
                }
            }
        }
        .onAppear { focused = true }
    }
}
