import SwiftUI
import Photos

struct ConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var saved = SavedShares.shared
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
                if let error { Text(error).foregroundStyle(.red) }
                Button { connect() } label: { if busy { ProgressView() } else { Text("Connect") } }
                    .disabled(busy || host.isEmpty || share.isEmpty || user.isEmpty)
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle("Windows share")
            // Cancel and swipe-down work even while connecting; the attempt is dropped.
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { attempt?.cancel(); dismiss() } } }
        }
        .onDisappear { finder.stop(); attempt?.cancel() }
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
                try await server.client.connectShare(name: server.name)
                // Addresses show the PC's name; a PC reached by IP address is asked for it.
                var known = name
                if known == nil, LocalNetwork.isAddress(host) { known = await LocalNetwork.netbiosName(host) }
                // Cancel closed the sheet while this was connecting: drop the connection.
                guard !Task.isCancelled else {
                    try? await server.client.disconnectShare()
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
        listing = true
        error = nil
        let host = self.host.trimmingCharacters(in: .whitespacesAndNewlines), user = self.user, password = self.password
        Task {
            defer { listing = false }
            do {
                shares = try await Share.list(host: host, user: user, password: password)
                if shares.isEmpty { error = "No shared folders were found on \(host)." }
                else if shares.count == 1 { share = shares[0] }
            } catch { self.error = error.localizedDescription }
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
    let grant: FolderGrant
    let root: URL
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
                            .disabled(transfers.running)
                    }
                } header: { Text("Save to") } footer: {
                    if transfers.running { Text("Waiting for the current copy to finish…") }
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
    @State private var picture: UIImage?
    @State private var request = PHInvalidImageRequestID
    var body: some View {
        Group {
            if let picture { Image(uiImage: picture).resizable().scaledToFill() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.frame(width: 36, height: 36).clipShape(RoundedRectangle(cornerRadius: 5))
        .onAppear {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return }
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 108, height: 108),
                                                            contentMode: .aspectFill, options: options) { image, _ in
                DispatchQueue.main.async { picture = image }
            }
        }
        .onDisappear { PHImageManager.default().cancelImageRequest(request) }
    }
}

struct ReportView: View {
    private enum PendingDelete {
        case file(path: String, remainingCopies: Int?)
        case emptyFolder(String)
        case allEmptyFolders([String])

        var title: String {
            switch self {
            case let .file(path, _): return "Delete “\((path as NSString).lastPathComponent)”?"
            case let .emptyFolder(path): return "Remove empty folder “\((path as NSString).lastPathComponent)”?"
            case let .allEmptyFolders(paths): return "Remove \(paths.count) empty folders?"
            }
        }

        var message: String {
            switch self {
            case let .file(path, remaining?):
                return "Permanently deletes \(path). \(remaining) identical \(remaining == 1 ? "copy stays" : "copies stay") in this folder."
            case let .file(path, nil):
                return "Permanently deletes \(path). This cannot be undone."
            case let .emptyFolder(path):
                return "Removes \(path) only if it is still empty."
            case .allEmptyFolders:
                return "Removes only folders that are still empty."
            }
        }
    }

    let session: ReportSession
    @ObservedObject var otherPane: Pane
    let onChanged: @MainActor () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var report: ScanReport
    @State private var busy = false
    @State private var error: String?
    @State private var pendingDelete: PendingDelete?
    @State private var viewing: ViewerRequest?
    @State private var viewerOutcome: ViewerOutcome?

    init(session: ReportSession, otherPane: Pane, onChanged: @escaping @MainActor () async -> Void) {
        self.session = session
        _otherPane = ObservedObject(wrappedValue: otherPane)
        self.onChanged = onChanged
        _report = State(initialValue: session.initial)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Size of extra copies", value: ByteCountFormatter.string(fromByteCount: report.reclaimable, countStyle: .file))
                    if report.skipped > 0 { Text("\(report.skipped) items could not be checked.").foregroundStyle(.secondary) }
                }
                Section {
                    if report.groups.isEmpty {
                        Text("No duplicate files found.").foregroundStyle(.secondary)
                    }
                    ForEach(report.groups.indices, id: \.self) { index in
                        let group = report.groups[index]
                        let each = index < report.groupSizes.count ? report.groupSizes[index] : 0
                        VStack(alignment: .leading, spacing: 6) {
                            Text(each > 0
                                 ? "\(group.count) copies · \(ByteCountFormatter.string(fromByteCount: each, countStyle: .file)) each"
                                 : "\(group.count) copies")
                                .font(.subheadline.weight(.semibold))
                            ForEach(group, id: \.self) { path in
                                HStack(spacing: 10) {
                                    Button { openPreview(path) } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: FileIcon.symbol(for: (path as NSString).lastPathComponent, isFolder: false))
                                                .foregroundStyle(.secondary)
                                            Text(path).font(.callout).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                            Spacer()
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    Button(role: .destructive) {
                                        pendingDelete = .file(path: path, remainingCopies: max(group.count - 1, 0))
                                    } label: {
                                        Image(systemName: "trash").font(.callout)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Delete \(path)")
                                }
                            }
                        }.padding(.vertical, 2)
                    }
                } header: { Text("Identical file contents") } footer: {
                    if !report.groups.isEmpty { Text("Tap a file to preview it before deleting an extra copy.") }
                }

                Section {
                    if report.largestFiles.isEmpty {
                        Text("No files found.").foregroundStyle(.secondary)
                    }
                    ForEach(report.largestFiles) { item in
                        HStack(spacing: 10) {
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
                            Button(role: .destructive) {
                                pendingDelete = .file(path: item.path, remainingCopies: nil)
                            } label: {
                                Image(systemName: "trash").font(.callout)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete \(item.path)")
                        }
                    }
                } header: { Text("Largest files") }

                Section("Empty folders") {
                    if report.emptyFolders.isEmpty {
                        Text("No empty folders found.").foregroundStyle(.secondary)
                    }
                    if report.emptyFolders.count > 1 {
                        Button("Remove all empty folders…", role: .destructive) {
                            pendingDelete = .allEmptyFolders(report.emptyFolders)
                        }
                    }
                    ForEach(report.emptyFolders, id: \.self) { folder in
                        HStack {
                            Label(folder, systemImage: "folder").font(.callout)
                            Spacer()
                            Button(role: .destructive) {
                                pendingDelete = .emptyFolder(folder)
                            } label: {
                                Image(systemName: "trash").font(.callout)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(folder)")
                        }
                    }
                }
            }
            .disabled(busy)
            .navigationTitle("Storage review")
            .toolbar {
                if busy {
                    ToolbarItem(placement: .cancellationAction) { ProgressView() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(busy)
                }
            }
        }
        .confirmationDialog(pendingDelete?.title ?? "Delete?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { choice in
            Button("Delete", role: .destructive) { performDelete(choice) }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { choice in
            Text(choice.message)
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
            ViewerView(request: request, other: otherPane)
        }
    }

    @MainActor private func openPreview(_ relativePath: String) {
        do {
            let url = try ScanReport.resolve(relativePath, in: session.root)
            if ArchiveTools.isBrowsable(url.lastPathComponent) {
                error = "Close Storage review to browse inside “\(url.lastPathComponent)”."
                return
            }
            let parent = url.deletingLastPathComponent()
            let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let entry = Entry(id: url.lastPathComponent, name: url.lastPathComponent, isFolder: false,
                              bytes: info?.fileSize.map { Int64($0) }, date: info?.contentModificationDate)
            let outcome = ViewerOutcome()
            viewerOutcome = outcome
            viewing = ViewerRequest(items: [entry], start: 0, source: .folder(session.grant, parent), outcome: outcome)
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func refreshReport() {
        guard !busy else { return }
        busy = true
        let grant = session.grant
        let root = session.root
        Task {
            defer { busy = false }
            do {
                report = try await Task.detached {
                    try withExtendedLifetime(grant) { try Files.read(root) { try ScanReport.scan($0) } }
                }.value
                await onChanged()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @MainActor private func performDelete(_ choice: PendingDelete) {
        guard !busy else { return }
        busy = true
        pendingDelete = nil
        let grant = session.grant
        let root = session.root
        Task {
            defer { busy = false }
            do {
                let updated = try await Task.detached {
                    try withExtendedLifetime(grant) {
                        switch choice {
                        case let .file(path, _):
                            try ScanReport.deleteFile(path, in: root)
                        case let .emptyFolder(path):
                            try ScanReport.deleteEmptyFolder(path, in: root)
                        case let .allEmptyFolders(paths):
                            // Deeper empty folders go first so newly emptied parents are picked up on the rescan.
                            for path in paths.sorted(by: { $0.count > $1.count }) {
                                try ScanReport.deleteEmptyFolder(path, in: root)
                            }
                        }
                        return try Files.read(root) { try ScanReport.scan($0) }
                    }
                }.value
                report = updated
                await onChanged()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
