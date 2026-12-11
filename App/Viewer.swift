import SwiftUI
import QuickLook
import AVKit
import AVFoundation
import Photos
import UniformTypeIdentifiers

// Set while the viewer is open; the pane refreshes afterwards if files were downloaded or edited.
final class ViewerOutcome {
    var downloaded = false
    var modified = false
}

struct ViewerRequest: Identifiable {
    let id = UUID()
    // The files of the pane's list, in the order shown, so the viewer can swipe through them.
    let items: [Entry]
    let start: Int
    let source: Location
    let outcome: ViewerOutcome
}

@MainActor
final class ViewerModel: ObservableObject {
    let items: [Entry]
    let source: Location
    private let outcome: ViewerOutcome
    @Published var index: Int
    @Published var revision = UUID()
    @Published private(set) var downloadedIDs = Set<String>()
    private var scratch: URL?
    private var prepared: [String: URL] = [:]
    private var inFlight: [String: Task<URL, Error>] = [:]
    private var activeMeters: [String: TransferMeter] = [:]
    private var closed = false

    init(_ request: ViewerRequest) {
        items = request.items
        source = request.source
        outcome = request.outcome
        index = min(max(request.start, 0), max(request.items.count - 1, 0))
    }

    var current: Entry { items[index] }
    private var isPhotos: Bool { if case .photos = source { return true }; return false }
    private var isRemoteOrStaged: Bool {
        switch source {
        case .share, .sftp, .webdav, .archive, .photos: return true
        default: return false
        }
    }

    // The folder a file sits in on disk. Photos and archive items have none.
    func sourceFolder(for entry: Entry) -> URL? {
        switch source {
        case .photos, .archive, .share, .sftp, .webdav: return nil
        default: return source.fileURL(for: entry)?.deletingLastPathComponent()
        }
    }
    func whereText(for entry: Entry) -> String {
        switch source {
        case let .photos(folder): return "Photos · " + (folder?.title ?? "All")
        case let .archive(ref, inner): return inner.isEmpty ? ref.name : ref.name + " / " + inner
        case .selectedFiles: return source.fileURL(for: entry)?.deletingLastPathComponent().lastPathComponent ?? source.title
        default: return source.title
        }
    }

    func page(_ index: Int) -> PageController {
        let entry = items[index]
        let cancelHidden = CADReader.handles(entry.name) || SCADDocument.handles(entry.name) || isRemoteOrStaged || entry.inCloud
        return PageController(index: index, cancelWhenHidden: cancelHidden) { [weak self] in
            guard let self else { return .failure("") }
            do { return try await self.content(for: entry) }
            catch is CancellationError { return .failure("") }
            catch { return .failure(error.localizedDescription) }
        }
    }

    private func content(for entry: Entry) async throws -> PageContent {
        if isPhotos { return try await photoContent(entry) }
        let url = try await file(for: entry)
        // DXF drawings open in Newexplorer's own drawing viewer; pictures they use are looked for next to them.
        if DXFDrawing.handles(url.lastPathComponent) {
            let drawing = try await Task.detached(priority: .userInitiated) { try DXFDrawing.load(url) }.value
            return .drawing(drawing, sourceFolder(for: entry))
        }
        // OpenSCAD (.scad) files open in the 3D + Code + Customizer + STEP/STL export view.
        if SCADDocument.handles(url.lastPathComponent) {
            let folder = sourceFolder(for: entry)
            let target = editableTarget(for: entry)
            let doc = try await Task.detached(priority: .userInitiated) { try PlainTextFile.load(url) }.value
            let parameters = SCADDocument.parseParameters(in: doc.text)
            let cancellation = try CADCancellation()
            var rendered: SCADRenderOutput?
            var renderError: String?
            do {
                rendered = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await Task.detached(priority: .userInitiated) {
                        try SCADDocument.evaluate(source: doc.text, folder: folder, cancellation: cancellation)
                    }.value
                } onCancel: { cancellation.cancel() }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                renderError = error.localizedDescription
            }
            let payload = SCADPagePayload(
                fileURL: url,
                sourceFolder: folder,
                editableTarget: target,
                document: doc,
                parameters: parameters,
                initialOutput: rendered,
                initialError: renderError,
                onRecordModified: { [weak self] in self?.outcome.modified = true }
            )
            return .scad(payload)
        }
        // Sliced Bambu Studio / OrcaSlicer files (.gcode.3mf) open in the G-code viewer, one plate at a time.
        if SlicedThreeMF.isSlicedName(url.lastPathComponent),
           let opened = try? await Task.detached(priority: .userInitiated, operation: { () -> SlicedThreeMF.Opened? in
               try SlicedThreeMF.open(url)
           }).value {
            let extras = GCodeViewExtras(partialCode: opened.first.partialCode, plates: opened.plates, plate: opened.plates.first,
                                         loadPlate: { plate in
                                             try await Task.detached(priority: .userInitiated) {
                                                 try SlicedThreeMF.loadPlate(url, plate: plate)
                                             }.value
                                         })
            return .gcode(opened.first.document, opened.first.model, extras)
        }
        // STL, OBJ, 3MF, STEP and IGES models open in the 3D view.
        if Model3DFile.handles(url.lastPathComponent) {
            let cancellation = CADReader.handles(url.lastPathComponent) ? try CADCancellation() : nil
            let model = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await Task.detached(priority: .userInitiated) {
                    try Model3DFile.load(url, cancellation: cancellation)
                }.value
            } onCancel: { cancellation?.cancel() }
            return .model(model, sourceFolder(for: entry))
        }
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .audiovisualContent) {
            return .video(AVPlayerItem(url: url))
        }
        if MarkdownDocument.handles(url.lastPathComponent) {
            let folder = sourceFolder(for: entry)
            if let rendered = try? await Task.detached(priority: .userInitiated, operation: { () -> (PlainTextDocument, String) in
                let doc = try PlainTextFile.load(url)
                let html = MarkdownDocument.renderHTML(doc.text, sourceFolder: folder)
                return (doc, html)
            }).value {
                return .markdown(rendered.0, rendered.1)
            }
        }
        // G-code of any size: files over 10 MB are read in pieces and the Code tab shows their beginning.
        if GCodeDocument.handles(url.lastPathComponent),
           let loaded = try? await Task.detached(priority: .userInitiated, operation: { try GCodeFileLoader.load(url) }).value {
            return .gcode(loaded.document, loaded.model, GCodeViewExtras(partialCode: loaded.partialCode))
        }
        if PlainTextFile.handles(url.lastPathComponent),
           let doc = try? await Task.detached(priority: .userInitiated, operation: { try PlainTextFile.load(url) }).value {
            return .text(doc, PlainTextFile.isMonospaced(url.lastPathComponent), url.lastPathComponent)
        }
        return .file(url)
    }

    // Photos show as Photos shows them: the edited version, and a Live Photo as its still image.
    private func photoContent(_ entry: Entry) async throws -> PageContent {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [entry.id], options: nil).firstObject else {
            throw ExplorerError("This photo is no longer available.")
        }
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            let item: AVPlayerItem = try await withCheckedThrowingContinuation { continuation in
                PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, info in
                    if let item { continuation.resume(returning: item) }
                    else { continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? ExplorerError("Photos could not supply this video.")) }
                }
            }
            return .video(item)
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        let image: UIImage = try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 4096, height: 4096),
                                                  contentMode: .aspectFit, options: options) { image, info in
                if let image { continuation.resume(returning: image) }
                else { continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? ExplorerError("Photos could not supply this photo.")) }
            }
        }
        return .image(image)
    }

    // A local file for the item: the file on disk, unpacked from an archive, or exported from Photos.
    // Deduplicates concurrent requests (e.g. Info/Share while loading) and supports cancellation.
    func file(for entry: Entry) async throws -> URL {
        if let ready = prepared[entry.id] { return ready }
        guard !closed else { throw CancellationError() }
        if let existing = inFlight[entry.id] {
            return try await existing.value
        }
        let meter = TransferMeter()
        activeMeters[entry.id] = meter
        let source = self.source
        let task = Task<URL, Error> { @MainActor in
            defer {
                inFlight.removeValue(forKey: entry.id)
                activeMeters.removeValue(forKey: entry.id)
            }
            let url: URL
            switch source {
            case let .archive(ref, _):
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                url = try await withTaskCancellationHandler {
                    try await Task.detached { try ArchiveTools.unpack(entry, from: ref, into: folder, meter: meter) }.value
                } onCancel: { meter.cancel() }
            case .photos:
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                url = try await withTaskCancellationHandler {
                    try await PhotosAccess.export(entry, into: folder, meter: meter)
                } onCancel: { meter.cancel() }
            case let .share(server, path):
                // A file on a Windows share is downloaded once, then opens like any other file.
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(try safeName(entry.name))
                try await withTaskCancellationHandler {
                    try await Transfer.download(entry, server: server, from: path, to: target, meter: meter)
                } onCancel: { meter.cancel() }
                url = target
            case let .sftp(session, path):
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(try safeName(entry.name))
                try await withTaskCancellationHandler {
                    try await Transfer.downloadSFTP(entry, session: session, from: path, to: target, meter: meter)
                } onCancel: { meter.cancel() }
                url = target
            case let .webdav(session, path):
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(try safeName(entry.name))
                try await withTaskCancellationHandler {
                    try await Transfer.downloadWebDAV(entry, session: session, from: path, to: target, meter: meter)
                } onCancel: { meter.cancel() }
                url = target
            default:
                guard let local = source.fileURL(for: entry) else { throw ExplorerError("“\(entry.name)” can’t be opened here.") }
                if entry.inCloud && !downloadedIDs.contains(entry.id) {
                    // A coordinated read waits for iCloud to download the file.
                    try await Task.detached {
                        try? Files.fm.startDownloadingUbiquitousItem(at: local)
                        try Files.read(local) { _ in }
                    }.value
                    outcome.downloaded = true
                    downloadedIDs.insert(entry.id)
                }
                url = local
            }
            guard !closed, !meter.isCancelled else { throw CancellationError() }
            prepared[entry.id] = url
            downloadedIDs.insert(entry.id)
            return url
        }
        inFlight[entry.id] = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            meter.cancel()
            task.cancel()
        }
    }

    // What Send copies. A photo or archive file already prepared for viewing is sent from there,
    // so it isn't exported or unpacked again; the result is the same as Copy and Paste.
    func sendSource(for entry: Entry) -> (entry: Entry, from: Location) {
        switch source {
        case .photos, .archive, .share, .sftp, .webdav:
            guard let ready = prepared[entry.id] else { break }
            let size = (try? ready.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            let file = Entry(id: ready.lastPathComponent, name: ready.lastPathComponent, isFolder: false, bytes: size, date: entry.date)
            return (file, .local(ready.deletingLastPathComponent()))
        default: break
        }
        return (entry, source)
    }

    func editableTarget(for entry: Entry) -> (url: URL, keep: AnyObject?)? {
        let isLocalNow = !entry.inCloud || downloadedIDs.contains(entry.id)
        guard !entry.isFolder, isLocalNow, PlainTextFile.canEdit(entry.name),
              (entry.bytes ?? 0) <= Int64(PlainTextFile.maxBytes) else { return nil }
        switch source {
        case let .folder(grant, folder):
            let url = folder.appendingPathComponent(entry.name)
            guard !Incoming.isInbox(url) else { return nil }
            return (url, grant)
        case let .place(place):
            guard entry.placeRole == .rootItem, let root = Places.shared.root(place) else { return nil }
            return (root.url.appendingPathComponent(entry.name), root)
        case let .selectedFiles(grants):
            guard let grant = grants.first(where: { $0.url.absoluteString == entry.id }),
                  !Incoming.isInbox(grant.url) else { return nil }
            return (grant.url, grant)
        default:
            return nil
        }
    }

    func remoteEditTarget(for entry: Entry) -> (url: URL, remoteSave: (URL) async throws -> Void)? {
        guard !entry.isFolder, PlainTextFile.canEdit(entry.name),
              (entry.bytes ?? 0) <= Int64(PlainTextFile.maxBytes),
              let localURL = prepared[entry.id] else { return nil }
        if case let .sftp(session, path) = source {
            let remotePath = session.child(path, entry.name)
            return (localURL, { updatedURL in
                try await session.uploadFile(at: updatedURL, toPath: remotePath, replacing: true)
            })
        }
        if case let .webdav(session, path) = source {
            let remotePath = session.child(path, entry.name)
            return (localURL, { updatedURL in
                try await session.uploadFile(at: updatedURL, toPath: remotePath, replacing: true)
            })
        }
        return nil
    }

    func markEdited(_ entry: Entry) {
        if case .sftp = source {
            // Keep staged local copy updated so viewer reloads the newly saved contents immediately.
        } else if case .webdav = source {
            // Keep staged local copy updated so viewer reloads the newly saved contents immediately.
        } else {
            prepared.removeValue(forKey: entry.id)
        }
        outcome.modified = true
        revision = UUID()
    }

    private func workspace() throws -> URL {
        if let scratch { return scratch }
        let made = try Files.workspace()
        Files.protectWorkspace(made)
        scratch = made
        return made
    }
    // Stops loading and removes the viewer's temporary files. With a transfer queue, the files are removed only
    // once the queue is empty, because a Send from the viewer copies the prepared file.
    func cleanup(deferringRemovalTo transfers: TransferCenter? = nil) {
        closed = true
        for meter in activeMeters.values { meter.cancel() }
        activeMeters.removeAll()
        let pending = Array(inFlight.values)
        for task in pending { task.cancel() }
        inFlight.removeAll()
        prepared.removeAll()
        guard let scratch else { return }
        self.scratch = nil
        let remove: @MainActor () -> Void = {
            Task.detached {
                for task in pending { _ = try? await task.value }
                Files.releaseWorkspace(scratch)
                try? FileManager.default.removeItem(at: scratch)
            }
        }
        if let transfers { transfers.whenIdle(remove) } else { remove() }
    }
}

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

// Full-screen viewer: swipe for the next or previous file, swipe in from the left edge (or pull the page down)
// to go back to the folder, tap a photo to hide or show the bars, Info, Edit, Share, and Send to the other pane.
struct ViewerView: View {
    @StateObject private var model: ViewerModel
    @ObservedObject private var other: Pane
    @ObservedObject private var transfers: TransferCenter
    @ObservedObject private var usbBridge = USBBridgeService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var sent = Set<String>()
    @State private var pendingSends = Set<String>()
    @State private var problem: String?
    @State private var showingInfo = false
    @State private var sharing: SharedFile?
    @State private var preparingShare = false
    @State private var editing: TextEditorRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Bars hidden by a tap on a photo; the viewer follows the finger during a back swipe or pull-down.
    @State private var chromeHidden = false
    @State private var dragOffset = CGSize.zero
    @State private var shown = false
    @State private var leaving = false
    @State private var size = CGSize.zero
    // Where the file's thumbnail is, so the viewer opens out of it and shrinks back into it (iOS 18 zoom).
    private let zoom: Namespace.ID?

    init(request: ViewerRequest, other: Pane, transfers: TransferCenter, zoom: Namespace.ID? = nil) {
        _model = StateObject(wrappedValue: ViewerModel(request))
        _other = ObservedObject(wrappedValue: other)
        _transfers = ObservedObject(wrappedValue: transfers)
        self.zoom = zoom
        _shown = State(initialValue: zoom != nil)
    }

    private var entry: Entry { model.current }
    private var showsSend: Bool {
        other.message == nil && SendRule.allows(other.location, sourceFolder: model.sourceFolder(for: entry), origin: model.source)
    }

    var body: some View {
        NavigationStack {
            PagerView(count: model.items.count, index: $model.index, page: model.page, close: { leave() },
                      drag: { follow($0) }, toggleChrome: {
                          withAnimation(Motion.quick(reduceMotion)) { chromeHidden.toggle() }
                      })
                .id(model.revision)
                .navigationTitle(entry.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }.accessibilityIdentifier("viewer-close")
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if let target = model.editableTarget(for: entry) {
                            let current = entry
                            Button {
                                editing = TextEditorRequest(url: target.url, keep: target.keep) {
                                    model.markEdited(current)
                                }
                            } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel("Edit text").accessibilityIdentifier("viewer-edit")
                        } else if let remote = model.remoteEditTarget(for: entry) {
                            let current = entry
                            Button {
                                editing = TextEditorRequest(url: remote.url, keep: nil, displayName: current.name,
                                                            remoteSave: remote.remoteSave) {
                                    model.markEdited(current)
                                }
                            } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel("Edit text").accessibilityIdentifier("viewer-edit")
                        }
                        Button { showingInfo = true } label: { Image(systemName: "info.circle") }
                            .accessibilityLabel("Info").accessibilityIdentifier("viewer-info")
                        Button(action: share) {
                            if preparingShare { ProgressView() } else { Image(systemName: "square.and.arrow.up") }
                        }.disabled(preparingShare).accessibilityLabel("Share").accessibilityIdentifier("viewer-share")
                    }
                }
                .toolbar(chromeHidden ? .hidden : .visible, for: .navigationBar)
                .safeAreaInset(edge: .bottom) {
                    if !chromeHidden { bottomBar.transition(Motion.bar(reduceMotion)) }
                }
        }
        .background(Color(uiColor: .systemBackground))
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { size = geometry.size }
                    .onChange(of: geometry.size) { _, new in size = new }
            }
        }
        .offset(dragOffset)
        .opacity(shown ? 1 : 0)
        .scaleEffect(shown || reduceMotion ? 1 : 0.96)
        .statusBarHidden(chromeHidden)
        .persistentSystemOverlays(chromeHidden ? .hidden : .automatic)
        .presentationBackground(.clear)
        .onAppear { withAnimation(Motion.spring(reduceMotion)) { shown = true } }
        .onChange(of: model.index) { _, _ in problem = nil }
        .conflictQuestion(transfers)
        .sheet(isPresented: $showingInfo) { InfoView(entry: entry, model: model) }
        .sheet(item: $editing) { TextEditorSheet(request: $0) }
        .sheet(item: $sharing) { ActivityView(items: [$0.url]).presentationDetents([.medium, .large]) }
        .onDisappear { model.cleanup(deferringRemovalTo: transfers) }
        .modifier(ViewerZoom(sourceID: entry.id, namespace: zoom))
    }

    // The viewer moves with the finger; nil means the swipe was let go short of closing, so it springs back.
    private func follow(_ offset: CGSize?) {
        guard !leaving else { return }
        if let offset { dragOffset = offset }
        else { withAnimation(Motion.spring(reduceMotion)) { dragOffset = .zero } }
    }
    // A back swipe or pull-down that went far enough: the viewer carries on off the screen, then closes.
    private func leave() {
        guard !leaving else { return }
        leaving = true
        if zoom != nil {
            // The zoom carries the page back into its thumbnail.
            withAnimation(Motion.spring(reduceMotion)) { dragOffset = .zero }
            dismiss()
            return
        }
        let exit: CGSize
        if reduceMotion { exit = dragOffset }
        else if dragOffset.height > dragOffset.width { exit = CGSize(width: 0, height: max(size.height, 400)) }
        else { exit = CGSize(width: max(size.width, 400), height: 0) }
        withAnimation(Motion.quick(reduceMotion)) {
            dragOffset = exit
            shown = false
        } completion: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { dismiss() }
        }
    }

    @ViewBuilder private var bottomBar: some View {
        if showsSend || problem != nil || transfers.running || usbBridge.pcTransfer != nil {
            VStack(spacing: 6) {
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                if let snapshot = usbBridge.pcTransfer { USBPCTransferBar(snapshot: snapshot) }
                if transfers.running {
                    TransferBar(center: transfers)
                }
                if showsSend {
                    let done = sent.contains(entry.id)
                    let pending = pendingSends.contains(entry.id)
                    Button(action: send) {
                        Label((done ? "Sent to " : pending ? "Queued/Sending to " : "Send to ") + other.location.addressText,
                              systemImage: done ? "checkmark.circle.fill" : "paperplane.fill")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(done || pending || other.busy)
                    .accessibilityIdentifier("viewer-send")
                    .sensoryFeedback(.success, trigger: done)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func send() {
        let current = entry
        guard !pendingSends.contains(current.id), !sent.contains(current.id) else { return }
        // A photo or file the viewer already loaded is sent from that copy, so it isn't downloaded or exported
        // again. The viewer's temporary files stay until the transfer queue is empty (see cleanup).
        let source = model.sendSource(for: current)
        pendingSends.insert(current.id)
        let target = other
        problem = nil
        transfers.start([source.entry], from: source.from, to: target.location, move: false) { report in
            pendingSends.remove(current.id)
            if report.done > 0 { sent.insert(current.id) }
            if let failure = report.failure { problem = failure }
            Task { await target.reload() }
        }
    }

    private func share() {
        let current = entry
        preparingShare = true
        problem = nil
        Task {
            defer { preparingShare = false }
            do { sharing = SharedFile(url: try await model.file(for: current)) }
            catch { problem = error.localizedDescription }
        }
    }
}

// Opens the viewer out of the file's thumbnail and closes it back into the thumbnail of the file shown.
struct ViewerZoom: ViewModifier {
    let sourceID: String
    let namespace: Namespace.ID?
    func body(content: Content) -> some View {
        if let namespace { content.navigationTransition(.zoom(sourceID: sourceID, in: namespace)) }
        else { content }
    }
}

// Pages are made only for the item shown and its neighbours.
struct PagerView: UIViewControllerRepresentable {
    let count: Int
    @Binding var index: Int
    let page: @MainActor (Int) -> PageController
    var close: () -> Void = {}
    // The viewer's offset while a back swipe or pull-down is under way; nil when it was let go short of closing.
    var drag: (CGSize?) -> Void = { _ in }
    // A single tap on a photo hides or shows the bars.
    var toggleChrome: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                         options: [.interPageSpacing: 16])
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        pager.setViewControllers([context.coordinator.make(index, in: pager)], direction: .forward, animated: false)
        context.coordinator.addBackSwipe(to: pager)
        return pager
    }
    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: PagerView
        init(_ parent: PagerView) { self.parent = parent }

        // A swipe in from the left edge goes back to the folder (closes the viewer), like the system back swipe.
        // Swipes that start anywhere else still move to the previous or next file.
        func addBackSwipe(to pager: UIPageViewController) {
            let swipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(backSwipe(_:)))
            swipe.edges = .left
            swipe.delegate = self
            pager.view.addGestureRecognizer(swipe)
        }
        // The viewer follows the finger, with a light tap when the swipe has gone far enough to close.
        private let feedback = ThresholdFeedback()
        @objc func backSwipe(_ swipe: UIScreenEdgePanGestureRecognizer) {
            guard let view = swipe.view else { return }
            let distance = swipe.translation(in: view).x
            switch swipe.state {
            case .began, .changed:
                parent.drag(CGSize(width: max(0, distance), height: 0))
                feedback.update(Self.closesOnBackSwipe(distance: distance, speed: 0, width: view.bounds.width))
            case .ended:
                feedback.reset()
                finishBackSwipe(distance: distance, speed: swipe.velocity(in: view).x, width: view.bounds.width)
            default:
                feedback.reset()
                parent.drag(nil)
            }
        }
        func finishBackSwipe(distance: CGFloat, speed: CGFloat, width: CGFloat) {
            if Self.closesOnBackSwipe(distance: distance, speed: speed, width: width) { parent.close() }
            else { parent.drag(nil) }
        }
        // Far enough (a third of the width, at most 120 points), or a quick flick that clearly moved inwards.
        nonisolated static func closesOnBackSwipe(distance: CGFloat, speed: CGFloat, width: CGFloat) -> Bool {
            guard distance > 0, width > 0 else { return false }
            return distance >= min(120, width / 3) || (speed >= 500 && distance >= 30)
        }
        // The page swipe, a zoomed photo or a 3D view under the finger waits until the edge swipe has failed,
        // which happens at once for a touch that doesn't start at the left edge. Gestures outside the viewer
        // (the system's own) never wait for it.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer is UIScreenEdgePanGestureRecognizer, let pagerView = gestureRecognizer.view,
                  let otherView = otherGestureRecognizer.view else { return false }
            return otherView.isDescendant(of: pagerView)
        }
        func make(_ index: Int, in pager: UIPageViewController) -> PageController {
            let page = parent.page(index)
            page.count = parent.count
            page.close = { [weak self] in self?.parent.close() }
            page.drag = { [weak self] offset in self?.parent.drag(offset) }
            page.toggleChrome = { [weak self] in self?.parent.toggleChrome() }
            page.step = { [weak self, weak pager] delta in
                guard let self, let pager else { return }
                self.go(delta, in: pager)
            }
            return page
        }
        // Moves to a neighbouring file without a swipe, for the 3D view's ‹ › buttons.
        // Taps during the slide are ignored, because a second slide on top of the first can crash the pager.
        private var moving = false
        func go(_ delta: Int, in pager: UIPageViewController) {
            guard !moving, let current = pager.viewControllers?.first as? PageController else { return }
            let target = current.index + delta
            guard target >= 0, target < parent.count else { return }
            moving = true
            pager.setViewControllers([make(target, in: pager)], direction: delta > 0 ? .forward : .reverse,
                                     animated: true) { [weak self] _ in
                self?.moving = false
            }
            parent.index = target
        }
        func pageViewController(_ pager: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
            guard let current = controller as? PageController, current.index > 0 else { return nil }
            return make(current.index - 1, in: pager)
        }
        func pageViewController(_ pager: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
            guard let current = controller as? PageController, current.index + 1 < parent.count else { return nil }
            return make(current.index + 1, in: pager)
        }
        func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let current = pager.viewControllers?.first as? PageController else { return }
            parent.index = current.index
        }
    }
}

enum PageContent {
    case file(URL)
    case text(PlainTextDocument, Bool, String)
    case markdown(PlainTextDocument, String)
    case gcode(PlainTextDocument, GCodeModel, GCodeViewExtras)
    case image(UIImage)
    case video(AVPlayerItem)
    case drawing(DXFDrawing, URL?)
    case scad(SCADPagePayload)
    case model(Model3DContent, URL?)
    case failure(String)
}

final class PageController: UIViewController, UIGestureRecognizerDelegate {
    let index: Int
    // How many files the viewer has, and how to move to a neighbour; set by the pager.
    var count = 1
    var step: ((Int) -> Void)?
    var close: (() -> Void)?
    var drag: ((CGSize?) -> Void)?
    var toggleChrome: (() -> Void)?
    private let cancelWhenHidden: Bool
    private let load: () async -> PageContent
    private var task: Task<Void, Never>?
    private var player: AVPlayer?
    private var previewSource: QuickLookSource?
    private let spinner = UIActivityIndicatorView(style: .large)
    // Pull down to go back to the folder, for videos, documents and text as well as photos (build 44).
    private var pullDown: UIPanGestureRecognizer?
    private var pullKind = PullKind.none
    private let pullFeedback = ThresholdFeedback()

    enum PullKind: Equatable {
        case none
        // Nothing inside scrolls up and down (a video): a downward drag anywhere closes.
        case still
        // Text, Markdown and G-code scroll here: a downward drag closes only at the top.
        case scrolling
        // Quick Look shows documents in another process, so how far they are scrolled can't be read:
        // a downward drag closes when it starts near the top of the page.
        case document
    }

    init(index: Int, cancelWhenHidden: Bool, load: @escaping () async -> PageContent) {
        self.index = index
        self.cancelWhenHidden = cancelWhenHidden
        self.load = load
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        startLoading()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if spinner.superview != nil && task == nil { startLoading() }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard cancelWhenHidden else { return }
        task?.cancel()
        task = nil
    }
    private func startLoading() {
        spinner.startAnimating()
        let load = self.load
        task = Task { [weak self] in
            let content = await load()
            guard let self, !Task.isCancelled else { return }
            self.spinner.removeFromSuperview()
            self.show(content)
        }
    }
    deinit { task?.cancel() }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        player?.pause()
    }

    private func show(_ content: PageContent) {
        switch content {
        case let .file(url):
            let source = QuickLookSource(url: url)
            previewSource = source
            let preview = QLPreviewController()
            preview.dataSource = source
            embed(preview)
            addPullDown(.document)
        case let .text(doc, mono, filename):
            embed(TextPreviewController(document: doc, monospaced: mono, filename: filename))
            addPullDown(.scrolling)
        case let .markdown(doc, html):
            embed(MarkdownPreviewController(document: doc, html: html))
            addPullDown(.scrolling)
        case let .gcode(doc, model, extras):
            embed(GCodePreviewController(document: doc, model: model, extras: extras))
            addPullDown(.scrolling)
        case let .image(image):
            let imageController = ZoomImageController(image: image)
            imageController.close = { [weak self] in self?.close?() }
            imageController.drag = { [weak self] offset in self?.drag?(offset) }
            imageController.toggleChrome = { [weak self] in self?.toggleChrome?() }
            embed(imageController)
        case let .drawing(drawing, folder):
            embed(DXFViewController(drawing: drawing, folder: folder))
        case let .scad(payload):
            embed(SCADViewController(payload: payload))
        case let .model(model, folder):
            embed(Model3DViewController(content: model, folder: folder))
        case let .video(item):
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let controller = AVPlayerViewController()
            let player = AVPlayer(playerItem: item)
            controller.player = player
            self.player = player
            embed(controller)
            addPullDown(.still)
        case let .failure(message):
            let label = UILabel()
            label.text = message.isEmpty ? "This item can’t be shown." : message
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .secondaryLabel
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                         label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                                         label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)])
        }
    }
    // A 3D view takes one-finger drags, so swiping between files is off while it shows.
    func lockPaging(_ locked: Bool) {
        guard let pager = parent as? UIPageViewController else { return }
        for case let scroll as UIScrollView in pager.view.subviews { scroll.isScrollEnabled = !locked }
    }

    private func addPullDown(_ kind: PullKind) {
        pullKind = kind
        guard pullDown == nil else { return }
        let pull = UIPanGestureRecognizer(target: self, action: #selector(pulled(_:)))
        pull.delegate = self
        view.addGestureRecognizer(pull)
        pullDown = pull
    }
    @objc private func pulled(_ pan: UIPanGestureRecognizer) {
        let distance = pan.translation(in: view).y
        switch pan.state {
        case .began, .changed:
            drag?(CGSize(width: 0, height: max(0, distance)))
            pullFeedback.update(ZoomImageController.closesOnPullDown(distance: distance, speed: 0, height: view.bounds.height))
        case .ended:
            pullFeedback.reset()
            if ZoomImageController.closesOnPullDown(distance: distance, speed: pan.velocity(in: view).y, height: view.bounds.height) { close?() }
            else { drag?(nil) }
        default:
            pullFeedback.reset()
            drag?(nil)
        }
    }
    // The scroll view under the finger that scrolls up and down, if there is one.
    private func verticalScroll(at point: CGPoint) -> UIScrollView? {
        var hit = view.hitTest(point, with: nil)
        while let current = hit, current !== view {
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled,
               scroll.contentSize.height + scroll.adjustedContentInset.top + scroll.adjustedContentInset.bottom > scroll.bounds.height + 1 {
                return scroll
            }
            hit = current.superview
        }
        return nil
    }
    /// Whether a drag starts a pull-down: mostly downwards, and only from the top where the page scrolls.
    /// `scrollAtTop` is nil when it can't be read; then the drag has to start within `topBand` of the top.
    nonisolated static func beginsPull(kind: PullKind, velocity: CGPoint, scrollAtTop: Bool?, startY: CGFloat, topBand: CGFloat) -> Bool {
        guard kind != .none, velocity.y > 0, velocity.y > abs(velocity.x) * 1.5 else { return false }
        switch kind {
        case .none: return false
        case .still: return scrollAtTop ?? true
        case .scrolling: return scrollAtTop ?? true
        case .document: return scrollAtTop ?? (startY <= topBand)
        }
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull else { return true }
        let start = pull.location(in: view)
        let atTop = verticalScroll(at: start).map { $0.contentOffset.y <= -$0.adjustedContentInset.top + 1 }
        return Self.beginsPull(kind: pullKind, velocity: pull.velocity(in: view), scrollAtTop: atTop,
                               startY: start.y, topBand: view.safeAreaInsets.top + 140)
    }
    // Sliders and buttons (a video's scrubber) keep their drags.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === pullDown else { return true }
        return !(touch.view is UIControl)
    }
    // Scrolling and the page swipe wait until a pull-down has failed, which happens at once when it can't start.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull else { return false }
        return otherGestureRecognizer.view is UIScrollView
    }

    private func embed(_ child: UIViewController) {
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child.view)
        child.didMove(toParent: self)
    }
}

final class QuickLookSource: NSObject, QLPreviewControllerDataSource {
    let url: URL
    init(url: URL) { self.url = url }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
}

// A photo that fits the screen, zooms with two fingers and double-tap, and pages when not zoomed.
// A single tap hides or shows the viewer's bars; pulling the photo down (when not zoomed) goes back to the folder.
final class ZoomImageController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let scroll = UIScrollView()
    private let imageView: UIImageView
    private var laidOutSize = CGSize.zero
    private let feedback = ThresholdFeedback()
    private var pullDown: UIPanGestureRecognizer?
    var close: (() -> Void)?
    var drag: ((CGSize?) -> Void)?
    var toggleChrome: (() -> Void)?

    init(image: UIImage) {
        imageView = UIImageView(image: image)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.delegate = self
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .fast
        imageView.contentMode = .scaleAspectFit
        scroll.addSubview(imageView)
        view.addSubview(scroll)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)
        let pull = UIPanGestureRecognizer(target: self, action: #selector(pulled(_:)))
        pull.delegate = self
        scroll.addGestureRecognizer(pull)
        pullDown = pull
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard scroll.bounds.size != laidOutSize else { return }
        laidOutSize = scroll.bounds.size
        fit()
    }
    private func fit() {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0,
              laidOutSize.width > 0, laidOutSize.height > 0 else { return }
        scroll.zoomScale = 1
        let scale = min(laidOutSize.width / image.size.width, laidOutSize.height / image.size.height)
        let fitted = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scroll.contentSize = fitted
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = max(4, 1 / scale)
        center()
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }
    private func center() {
        let bounds = scroll.bounds.size
        let content = scroll.contentSize
        let x = max(0, (bounds.width - content.width) / 2)
        let y = max(0, (bounds.height - content.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }
    // Build 42 closed the viewer on a tap beside the photo, which was easy to do by accident.
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        toggleChrome?()
    }
    @objc private func pulled(_ pan: UIPanGestureRecognizer) {
        let distance = pan.translation(in: view).y
        switch pan.state {
        case .began, .changed:
            drag?(CGSize(width: 0, height: max(0, distance)))
            feedback.update(Self.closesOnPullDown(distance: distance, speed: 0, height: view.bounds.height))
        case .ended:
            feedback.reset()
            if Self.closesOnPullDown(distance: distance, speed: pan.velocity(in: view).y, height: view.bounds.height) { close?() }
            else { drag?(nil) }
        default:
            feedback.reset()
            drag?(nil)
        }
    }
    // Starts only for a mostly downward drag on a photo that isn't zoomed in.
    nonisolated static func beginsPullDown(velocity: CGPoint, zoomedIn: Bool) -> Bool {
        !zoomedIn && velocity.y > 0 && velocity.y > abs(velocity.x) * 1.5
    }
    // Far enough (a quarter of the height, at most 140 points), or a quick flick downwards.
    nonisolated static func closesOnPullDown(distance: CGFloat, speed: CGFloat, height: CGFloat) -> Bool {
        guard distance > 0, height > 0 else { return false }
        return distance >= min(140, height / 4) || (speed >= 800 && distance >= 40)
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull else { return true }
        return Self.beginsPullDown(velocity: pull.velocity(in: view), zoomedIn: scroll.zoomScale > scroll.minimumZoomScale + 0.01)
    }
    // The page swipe waits until a pull-down has failed, which happens at once for a sideways swipe.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull, let other = otherGestureRecognizer.view else { return false }
        return other is UIScrollView && other !== scroll
    }
    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if scroll.zoomScale > 1 {
            scroll.setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
        }
    }
}

// A light tap when a swipe crosses the point where letting go closes the viewer.
@MainActor final class ThresholdFeedback {
    private let generator = UIImpactFeedbackGenerator(style: .light)
    private var past = false
    func update(_ isPast: Bool) {
        if isPast && !past { generator.impactOccurred() }
        past = isPast
    }
    func reset() { past = false }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
