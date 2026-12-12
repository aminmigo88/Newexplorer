import SwiftUI
import Combine
import UniformTypeIdentifiers
import QuickLook
import Photos

struct ScrollRestore: Equatable {
    let token = UUID()
    let rowID: String
    let highlight: Bool
}

struct FolderNavigationState {
    var anchorID: String?
    var photoLimit: Int
}

struct SendTarget: Identifiable {
    let id: String
    let label: String
    let pane: Pane
}

@MainActor
final class Pane: ObservableObject {
    @Published var location: Location { didSet { updateCompanionPing() } }
    private var companionPing: Task<Void, Never>?
    private weak var pingedSession: WebDAVSession?
    /// While this pane shows a PC running NewExplorer Companion over Wi-Fi, tells it about every
    /// 15 seconds that the iPhone is still browsing it.
    private func updateCompanionPing() {
        guard case let .webdav(session, _) = location, session.capabilities.isCompanion else {
            companionPing?.cancel()
            companionPing = nil
            pingedSession = nil
            return
        }
        if let pingedSession, pingedSession === session, companionPing != nil { return }
        companionPing?.cancel()
        pingedSession = session
        companionPing = Task { [weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let session else { return }
                await session.companionPing()
            }
        }
    }
    @Published var rows: [Entry] = [] { didSet { resort() } }
    @Published var query = "" {
        didSet {
            refilter()
            // A search covers the whole Photos folder, not only the photos loaded so far.
            if !query.isEmpty, case .photos(.some) = location, !photosComplete { Task { await loadAllPhotos() } }
            if query != oldValue { searchDeeply() }
        }
    }
    @Published var showHidden = false {
        didSet {
            refilter()
            if !showHidden { marked.formIntersection(shown.map(\.id)) }
            if showHidden != oldValue { searchDeeply() }
        }
    }
    // Search inside subfolders and optional full-text grep inside files.
    @Published var deepSearch = false { didSet { if deepSearch != oldValue { searchDeeply() } } }
    @Published var contentSearch = false { didSet { if contentSearch != oldValue { searchDeeply() } } }
    @Published private(set) var found: [Entry]?
    @Published private(set) var homes: [String: Location] = [:]
    @Published private(set) var searching = false
    private var searchTask: Task<Void, Never>?
    // What the list shows: the results from subfolders while searching them, otherwise this folder's rows.
    var listed: [Entry] {
        guard let found else { return shown }
        let hidden = hiddenNow
        return hidden.isEmpty ? found : found.filter { !hidden.contains($0.id) }
    }
    // Rows deleted while Undo is still offered, by folder: hidden until the delete is done or undone.
    @Published private(set) var pendingRemoval: [String: Set<String>] = [:]
    private var hiddenNow: Set<String> { pendingRemoval[location.navigationKey] ?? [] }
    func hidePending(_ ids: Set<String>, at place: Location) {
        pendingRemoval[place.navigationKey, default: []].formUnion(ids)
        marked.subtract(ids)
        refilter()
    }
    func showPending(_ ids: Set<String>, at place: Location) {
        let key = place.navigationKey
        guard var hidden = pendingRemoval[key] else { return }
        hidden.subtract(ids)
        pendingRemoval[key] = hidden.isEmpty ? nil : hidden
        refilter()
    }
    // The rows as shown: sorted once when the rows or the order change, filtered when the search changes.
    @Published private(set) var shown: [Entry] = []
    private var sorted: [Entry] = []
    @Published var marked = Set<String>()
    @Published var busy = false
    @Published var message: String?
    @Published var archivePasswordPrompt: (url: URL, parent: Location, message: String)?
    @Published var photoLimit = 150
    @Published var loadingMore = false
    // True when every photo of the open Photos folder is in the list.
    @Published private(set) var photosComplete = true
    private var generation = UUID()
    private let savedFolderKey: String
    private var restoreKey: String { savedFolderKey + ".active" }
    @Published private(set) var savedFolderName: String?
    @Published var bookmarkWarning: String?
    @Published var info: String?
    private var newFolderAliases: [FolderAliasRequest] = []
    func takeFolderAliases() -> [FolderAliasRequest] {
        defer { newFolderAliases = [] }
        return newFolderAliases
    }
    @Published var selecting = false

    // Per-folder scroll/limit preservation and Back/Forward history.
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var pendingScrollTarget: ScrollRestore?
    private var backStack: [Location] = []
    private var forwardStack: [Location] = []
    private var folderStates: [String: FolderNavigationState] = [:]
    private var visibleRowIDs = Set<String>()

    // Persistent sorting: per-folder overrides backed by SortStore, falling back to global default or legacy per-pane preference.
    private let sortStore: SortStore
    private let storedFileFallback: ListOrder
    private let storedPhotoFallback: ListOrder
    private var appliedSortOrder: ListOrder?
    private var sortCancellable: AnyCancellable?
    private var placeKey: String { savedFolderKey + ".place" }

    init(label: String, sortStore: SortStore? = nil) {
        let resolvedStore = sortStore ?? .shared
        self.sortStore = resolvedStore
        location = .appFiles
        savedFolderKey = "savedFolder." + label
        let defaults = UserDefaults.standard
        savedFolderName = defaults.string(forKey: savedFolderKey + ".name")
        storedFileFallback = ListOrder(stored: defaults.string(forKey: savedFolderKey + ".sort"), fallback: ListOrder(key: .name))
        storedPhotoFallback = ListOrder(stored: defaults.string(forKey: savedFolderKey + ".photoSort"), fallback: ListOrder(key: .date))
        sortCancellable = resolvedStore.$revision.dropFirst().sink { [weak self] _ in
            self?.handleSortStoreChange()
        }
    }

    var isPhotos: Bool { if case .photos = location { return true }; return false }
    var isPhotosTop: Bool { if case .photos(nil) = location { return true }; return false }
    var fileSort: ListOrder {
        let fallback = sortStore.hasDefault(isPhotos: false) ? sortStore.defaultFileSort : storedFileFallback
        return sortStore.order(for: isPhotos ? .appFiles : location, fallback: fallback)
    }
    var photoSort: ListOrder {
        let fallback = sortStore.hasDefault(isPhotos: true) ? sortStore.defaultPhotoSort : storedPhotoFallback
        return sortStore.order(for: isPhotos ? location : .photos(nil), fallback: fallback)
    }
    var sortOrder: ListOrder { isPhotos ? photoSort : fileSort }
    var hasFolderSortOverride: Bool { sortStore.hasFolderOverride(for: location) }

    private func resort() {
        let order = sortOrder
        appliedSortOrder = order
        sorted = isPhotosTop ? rows : order.sorted(rows)
        refilter()
    }
    private func refilter() {
        let hidden = hiddenNow
        shown = sorted.filter {
            (showHidden || !$0.name.hasPrefix(".")) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
                && !hidden.contains($0.id)
        }
    }
    private func handleSortStoreChange() {
        objectWillChange.send()
        let order = sortOrder
        guard order != appliedSortOrder else { return }
        resort()
        if let found { self.found = order.sorted(found) }
        if case .photos(.some) = location { Task { await refresh() } }
    }
    private func searchDeeply() {
        searchTask?.cancel()
        let wantsGrep = contentSearch && DeepSearch.supportsContentSearch(location)
        guard (deepSearch || wantsGrep), !query.isEmpty, DeepSearch.supports(location) else {
            found = nil
            homes = [:]
            searching = false
            return
        }
        let text = query, place = location, hidden = showHidden, ticket = generation
        searching = true
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            do {
                let results = try await DeepSearch.run(text, in: place, hidden: hidden, contentSearch: wantsGrep)
                guard !Task.isCancelled, generation == ticket, query == text else { return }
                setSearchResults(results)
            } catch {
                guard !Task.isCancelled else { return }
                info = "The search stopped. \(error.localizedDescription)"
                found = []
            }
            searching = false
        }
    }
    func setSearchResults(_ results: [Found]) {
        homes = Dictionary(results.map { ($0.entry.id, $0.home) }, uniquingKeysWith: { first, _ in first })
        found = sortOrder.sorted(results.map(\.entry))
    }
    // Deep-search results swipe only through files in the exact same folder, not unrelated folders with the same label.
    func viewerSiblings(for row: Entry) -> (items: [Entry], start: Int, source: Location)? {
        guard found != nil, let folder = homes[row.id] else { return nil }
        let files = listed.filter { !$0.isFolder && (homes[$0.id]?.sameContainer(as: folder) == true) }
        return (files, files.firstIndex { $0.id == row.id } ?? 0, folder)
    }
    // A row's own Delete menu item targets only that row without altering marked items; Delete selected uses the visible selection.
    func deleteTargets(forContextRow row: Entry?) -> [Entry] {
        if let row { return [row] }
        return listed.filter { marked.contains($0.id) }
    }
    // iOS gives no sizes for photos, so the Photos list offers the other keys.
    var sortKeys: [SortKey] { isPhotos ? [.name, .date, .kind] : SortKey.allCases }
    // Choosing the current key again reverses the order. Persists for the current folder.
    func sort(by key: SortKey) {
        let current = sortOrder
        let next = ListOrder(key: key, reversed: key == current.key ? !current.reversed : false, foldersFirst: current.foldersFirst)
        sortStore.setOrder(next, for: location)
    }
    func setFoldersFirst(_ on: Bool) {
        let current = sortOrder
        guard current.foldersFirst != on else { return }
        let next = ListOrder(key: current.key, reversed: current.reversed, foldersFirst: on)
        sortStore.setOrder(next, for: location)
    }
    func applySortAsDefault(clearOverrides: Bool = true) {
        sortStore.applyAsDefault(sortOrder, isPhotos: isPhotos, clearOverrides: clearOverrides)
    }
    func resetFolderSort() {
        sortStore.resetFolder(location)
    }
    func setSelecting(_ on: Bool) {
        selecting = on
        if !on { marked.removeAll() }
    }

    // Navigation state tracking for scroll position restoration and Back/Forward.
    func rowAppeared(_ id: String) { visibleRowIDs.insert(id) }
    func rowDisappeared(_ id: String) { visibleRowIDs.remove(id) }
    func visibleTopRowID() -> String? {
        guard !visibleRowIDs.isEmpty else { return nil }
        return listed.first(where: { visibleRowIDs.contains($0.id) })?.id
    }
    func consumePendingScrollTarget(_ token: UUID) {
        if pendingScrollTarget?.token == token { pendingScrollTarget = nil }
    }
    private func syncHistoryFlags() {
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
    }
    func goBack() async {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(location)
        if forwardStack.count > 50 { forwardStack.removeFirst(forwardStack.count - 50) }
        syncHistoryFlags()
        await open(previous, recordHistory: false)
    }
    func goForward() async {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(location)
        if backStack.count > 50 { backStack.removeFirst(backStack.count - 50) }
        syncHistoryFlags()
        await open(next, recordHistory: false)
    }
    func goToParent() async {
        guard let parent = location.parent else { return }
        await open(parent)
    }

    func start() async {
        let defaults = UserDefaults.standard
        var note: String?
        if let data = defaults.data(forKey: spotKey), let spot = try? JSONDecoder().decode(PaneSpot.self, from: data) {
            if await restore(spot, note: &note, recordHistory: false) { return }
        }
        if let raw = defaults.string(forKey: placeKey), let place = Place(rawValue: raw) { await open(.place(place), recordHistory: false) }
        else if defaults.bool(forKey: restoreKey) { await reopenFolder(recordHistory: false) }
        else { await refresh() }
        if let note { info = note }
    }
    private var spotKey: String { savedFolderKey + ".spot" }
    // Saves where the pane is, so it reopens in the same folder after a relaunch.
    private func saveSpot() {
        let defaults = UserDefaults.standard
        guard let spot = spot(for: location.base), let data = try? JSONEncoder().encode(spot) else {
            defaults.removeObject(forKey: spotKey)
            return
        }
        defaults.set(data, forKey: spotKey)
    }
    var favoriteSpot: PaneSpot? {
        if case .archive = location { return nil }
        return spot(for: location, requireRestoreKey: false)
    }
    func openFavorite(_ favorite: FavoriteLocation) async {
        do {
            if let data = favorite.bookmark {
                let (grant, _) = try FolderGrant.restore(data)
                let url = PaneSpot.descend(grant.url, favorite.spot.path)
                guard PaneSpot.path(from: grant.url, to: url) == favorite.spot.path else {
                    throw ExplorerError("The saved folder is unavailable.")
                }
                // Open directly without overwriting the pane's saved "Reopen" bookmark.
                await open(.folder(grant, url))
            } else {
                var note: String?
                if !(await restore(favorite.spot, note: &note, recordHistory: true)) { info = note ?? "This favorite is unavailable." }
            }
        } catch { info = error.localizedDescription }
    }
    private func spot(for location: Location, requireRestoreKey: Bool = true) -> PaneSpot? {
        switch location {
        case let .folder(grant, url):
            guard let path = PaneSpot.path(from: grant.url, to: url) else { return nil }
            let documents = Files.samePath(grant.url, Location.documents)
            if let place = grant.place {
                if grant.isPlaceRoot { return PaneSpot(kind: .placeRoot, place: place.rawValue, path: path) }
                if documents { return PaneSpot(kind: .placeApp, place: place.rawValue, path: path) }
                guard let id = Places.shared.savedID(for: grant, in: place) else { return nil }
                return PaneSpot(kind: .placeFolder, place: place.rawValue, id: id, path: path)
            }
            if documents { return PaneSpot(kind: .appFiles, path: path) }
            // The pane's own Files folder, reopened from its bookmark.
            if requireRestoreKey {
                guard UserDefaults.standard.bool(forKey: restoreKey) else { return nil }
            }
            return PaneSpot(kind: .folder, path: path)
        case let .place(place):
            return PaneSpot(kind: .place, place: place.rawValue)
        case let .photos(folder):
            return PaneSpot(kind: .photos, id: folder?.id, name: folder?.title)
        case let .share(server, path):
            guard let saved = SavedShares.shared.match(server) else { return nil }
            return PaneSpot(kind: .share, id: saved.id, path: path.split(separator: "/").map(String.init))
        case let .sftp(session, path):
            guard let saved = SavedSFTPServers.shared.match(session) else { return nil }
            return PaneSpot(kind: .sftp, id: saved.id, path: SFTPSession.normalizePath(path).split(separator: "/").map(String.init))
        case let .webdav(session, path):
            guard let saved = SavedWebDAVServers.shared.match(session) else { return nil }
            return PaneSpot(kind: .webdav, id: saved.id, path: WebDAVSession.normalizePath(path).split(separator: "/").map(String.init))
        case .selectedFiles, .archive:
            return nil
        }
    }
    // Reopens a saved spot. False when it is gone, so the earlier rules decide.
    private func restore(_ spot: PaneSpot, note: inout String?, recordHistory: Bool = false) async -> Bool {
        let place = spot.place.flatMap(Place.init(rawValue:))
        switch spot.kind {
        case .appFiles:
            let documents = Location.documents
            await open(.folder(FolderGrant(documents), PaneSpot.descend(documents, spot.path)), recordHistory: recordHistory)
        case .folder:
            guard UserDefaults.standard.data(forKey: savedFolderKey) != nil else { return false }
            await reopenFolder(recordHistory: recordHistory)
            guard !spot.path.isEmpty, message == nil, case let .folder(grant, _) = location else { return true }
            await open(.folder(grant, PaneSpot.descend(grant.url, spot.path)), recordHistory: false)
        case .place:
            guard let place else { return false }
            await open(.place(place), recordHistory: recordHistory)
        case .placeRoot:
            guard let place, let root = Places.shared.root(place) else { return false }
            if spot.path.isEmpty { await open(.place(place), recordHistory: recordHistory) }
            else { await open(.folder(root, PaneSpot.descend(root.url, spot.path)), recordHistory: recordHistory) }
        case .placeFolder:
            guard let place, let id = spot.id, let grant = Places.shared.folderGrant(id: id, in: place) else { return false }
            await open(.folder(grant, PaneSpot.descend(grant.url, spot.path)), recordHistory: recordHistory)
        case .placeApp:
            guard let place else { return false }
            let documents = Location.documents
            await open(.folder(FolderGrant(documents, place: place, isPlaceRoot: false), PaneSpot.descend(documents, spot.path)), recordHistory: recordHistory)
        case .photos:
            // Photos reopens only when access was already given, so a launch never starts with a permission question.
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { return false }
            let folder = spot.id.flatMap { PhotoFolder(entry: Entry(id: $0, name: spot.name ?? "", isFolder: true, bytes: nil, date: nil)) }
            await open(.photos(folder), recordHistory: recordHistory)
        case .share:
            guard let id = spot.id, let saved = SavedShares.shared.all.first(where: { $0.id == id }) else { return false }
            do {
                if try await connect(saved, path: spot.path, recordHistory: recordHistory) { return true }
            } catch {}
            note = "Couldn’t reconnect to \(saved.title). Choose it again from the location menu."
            return false
        case .sftp:
            guard let id = spot.id, let saved = SavedSFTPServers.shared.all.first(where: { $0.id == id }) else { return false }
            do {
                if try await connectSFTP(saved, path: spot.path, recordHistory: recordHistory) { return true }
            } catch {}
            note = "Couldn’t reconnect to \(saved.title). Choose it again from the location menu."
            return false
        case .webdav:
            guard let id = spot.id, let saved = SavedWebDAVServers.shared.all.first(where: { $0.id == id }) else { return false }
            do {
                if try await connectWebDAV(saved, path: spot.path, recordHistory: recordHistory) { return true }
            } catch {}
            note = "Couldn’t reconnect to \(saved.title). Choose it again from the location menu."
            return false
        }
        return true
    }
    // Connects to a remembered WebDAV / Companion server. False when its credentials are missing.
    @discardableResult
    func connectWebDAV(_ saved: SavedWebDAVServer, path: [String] = [], recordHistory: Bool = true) async throws -> Bool {
        guard let auth = SavedWebDAVServers.shared.auth(for: saved) else { return false }
        let ticket = generation
        busy = true
        defer { if generation == ticket { busy = false } }
        let session = try await WebDAVSession.connect(
            url: saved.urlString,
            auth: auth,
            pinnedCertSHA256: saved.pinnedCertSHA256,
            displayName: saved.title
        )
        guard generation == ticket else {
            session.disconnect()
            return false
        }
        busy = false
        let target = path.isEmpty ? "/" : "/" + path.joined(separator: "/")
        await open(.webdav(session, target), recordHistory: recordHistory)
        return true
    }
    // Connects to a remembered SFTP server. False when its credentials or pinned host key are missing.
    @discardableResult
    func connectSFTP(_ saved: SavedSFTPServer, path: [String] = [], recordHistory: Bool = true) async throws -> Bool {
        guard !saved.hostPublicKey.isEmpty, let auth = SavedSFTPServers.shared.auth(for: saved) else { return false }
        let ticket = generation
        busy = true
        defer { if generation == ticket { busy = false } }
        let session = try await SFTPSession.connect(
            host: saved.host,
            port: saved.port,
            user: saved.user,
            auth: auth,
            pinnedHostKey: saved.hostPublicKey,
            displayName: saved.title
        )
        guard generation == ticket else {
            await session.disconnect()
            return false
        }
        busy = false
        let target = path.isEmpty ? session.homePath : "/" + path.joined(separator: "/")
        await open(.sftp(session, target), recordHistory: recordHistory)
        return true
    }
    // Connects to a remembered Windows share. False when its password isn't in the Keychain.
    @discardableResult
    func connect(_ saved: SavedShare, path: [String] = [], recordHistory: Bool = true) async throws -> Bool {
        guard let password = SavedShares.shared.password(for: saved) else { return false }
        let ticket = generation
        busy = true
        defer { if generation == ticket { busy = false } }
        let server = try Share(host: saved.host, share: saved.share, user: saved.user, password: password)
        try await Share.checkAnswering(server.host)
        guard generation == ticket else { return false }
        try await server.backend.connect(share: server.name)
        guard generation == ticket else {
            try? await server.backend.disconnect()
            return false
        }
        var known = saved
        if known.name == nil, LocalNetwork.isAddress(saved.host), let name = await LocalNetwork.netbiosName(saved.host) {
            known.name = name
            SavedShares.shared.update(known)
        }
        guard generation == ticket else {
            try? await server.backend.disconnect()
            return false
        }
        server.displayName = known.name ?? saved.host
        busy = false
        await open(.share(server, path.isEmpty ? "/" : "/" + path.joined(separator: "/")), recordHistory: recordHistory)
        return true
    }
    func reopenFolder(recordHistory: Bool = true) async {
        let defaults = UserDefaults.standard
        do {
            guard let data = defaults.data(forKey: savedFolderKey) else { throw ExplorerError("Select the folder in Files again.") }
            let (grant, stale) = try FolderGrant.restore(data)
            await useFolder(grant, saveBookmark: stale, recordHistory: recordHistory)
        } catch {
            defaults.set(false, forKey: restoreKey)
            message = "Choose the saved folder again in Files. \(error.localizedDescription)"
        }
    }
    // Acquire security-scoped grants while the picker's callback still owns the URLs.
    @discardableResult
    func finishPicking(_ urls: [URL], mode: FilesPickerMode) -> Task<Void, Never>? {
        guard let url = urls.first else { return nil }
        switch mode {
        case .folder:
            let grant = FolderGrant(url)
            return Task { await useFolder(grant, saveBookmark: true) }
        case .files:
            var seen = Set<URL>()
            let grants = urls.filter { seen.insert($0).inserted }.map(FolderGrant.init)
            return Task { await open(.selectedFiles(grants)) }
        case let .placeRoot(place), let .placeFolders(place):
            return Task { await addToPlace(place, urls) }
        }
    }

    func useFolder(_ grant: FolderGrant, saveBookmark: Bool, recordHistory: Bool = true) async {
        // The top of On My iPhone or iCloud Drive opens as the combined list.
        if Place.root(of: grant.url) != nil {
            do {
                if let place = try Places.shared.setRoot(grant.url) { await open(.place(place), recordHistory: recordHistory) }
            } catch {
                message = "Couldn’t keep access to \(grant.url.lastPathComponent). \(error.localizedDescription)"
            }
            return
        }
        await open(.folder(grant, grant.url), recordHistory: recordHistory)
        guard case let .folder(current, _) = location, current === grant, message == nil else { return }
        let defaults = UserDefaults.standard
        if saveBookmark {
            do {
                defaults.set(try grant.bookmark(), forKey: savedFolderKey)
                savedFolderName = grant.url.lastPathComponent
                defaults.set(savedFolderName, forKey: savedFolderKey + ".name")
            } catch {
                bookmarkWarning = "Folder opened for this session. Files could not save a shortcut."
                return
            }
        }
        defaults.set(true, forKey: restoreKey)
        saveSpot()
    }
    func addToPlace(_ place: Place, _ urls: [URL]) async {
        let result = await Places.shared.add(urls, to: place)
        newFolderAliases.append(contentsOf: result.aliases)
        await open(.place(place))
        var parts: [String] = []
        if result.added > 0 { parts.append(result.added == 1 ? "Added 1 folder." : "Added \(result.added) folders.") }
        for root in result.roots { parts.append("\(root.title) top level saved.") }
        if result.already > 0 { parts.append(result.already == 1 ? "1 was already in the list." : "\(result.already) were already in the list.") }
        if result.failed > 0 { parts.append("\(result.failed) couldn’t be saved. Add again.") }
        info = parts.isEmpty ? nil : parts.joined(separator: " ")
    }
    func open(_ next: Location, fromRowID: String? = nil, recordHistory: Bool = true) async {
        let previous = location
        let previousKey = previous.navigationKey
        let nextKey = next.navigationKey

        // Remember the current folder's anchor row and loaded photo page before leaving.
        let outgoingAnchor = fromRowID ?? visibleTopRowID()
        if outgoingAnchor != nil || photoLimit != 150 {
            folderStates[previousKey] = FolderNavigationState(anchorID: outgoingAnchor, photoLimit: photoLimit)
        }
        if recordHistory && previousKey != nextKey {
            backStack.append(previous)
            if backStack.count > 50 { backStack.removeFirst(backStack.count - 50) }
            forwardStack.removeAll()
            syncHistoryFlags()
        }

        let savedState = folderStates[nextKey]
        let inferredChild = previous.childRowID(inside: next)
        let restoreTarget: ScrollRestore? = {
            if let childID = inferredChild {
                return ScrollRestore(rowID: childID, highlight: true)
            }
            if let anchorID = savedState?.anchorID {
                return ScrollRestore(rowID: anchorID, highlight: false)
            }
            return nil
        }()

        let defaults = UserDefaults.standard
        if case let .folder(old, _) = previous.base, case let .folder(new, _) = next.base, old === new {
            // Navigating inside a connected folder, or into an archive there, keeps its saved root.
        } else {
            defaults.set(false, forKey: restoreKey)
        }
        // A pane left in On My iPhone or iCloud Drive reopens it on launch.
        switch next.base {
        case let .place(place): defaults.set(place.rawValue, forKey: placeKey)
        case let .folder(grant, _) where grant.place != nil: break
        default: defaults.removeObject(forKey: placeKey)
        }
        bookmarkWarning = nil
        info = nil
        query = ""
        location = next
        saveSpot()
        photoLimit = savedState?.photoLimit ?? 150
        photosComplete = true
        await refresh(restoreScrollTo: restoreTarget)
    }
    // Adds the next photos below the ones shown, so the list keeps its place.
    func loadMorePhotos() async { await loadPhotos(limit: photoLimit == .max ? nil : photoLimit + 150) }
    // Searching needs the whole folder, so the rest of it is loaded in the background.
    func loadAllPhotos() async { await loadPhotos(limit: nil) }
    private func loadPhotos(limit: Int?) async {
        guard case let .photos(folder?) = location, !loadingMore, !busy, !photosComplete else { return }
        loadingMore = true
        defer { loadingMore = false }
        let ticket = generation
        let order = sortOrder
        do {
            let result = try await PhotosAccess.list(folder, limit: limit, oldestFirst: order.key == .date && order.reversed)
            guard generation == ticket else { return }
            // Int.max marks a folder loaded in full, so a reload keeps all of it.
            photoLimit = limit ?? .max
            photosComplete = limit == nil || result.count < photoLimit
            rows = result
        } catch {
            if generation == ticket { info = "Couldn’t load more photos. \(error.localizedDescription)" }
        }
    }
    // Lists the location. Photos come in date order from Photos itself; sorting by name or kind needs them all.
    private func fetch() async throws -> [Entry] {
        guard case let .photos(folder) = location else { return try await Directory.list(location) }
        guard let folder else { return try await PhotosAccess.folders() }
        let order = sortOrder
        let limit = order.key != .date || photoLimit == .max ? nil : photoLimit
        let result = try await PhotosAccess.list(folder, limit: limit, oldestFirst: order.key == .date && order.reversed)
        photosComplete = limit == nil || result.count < photoLimit
        return result
    }
    // Reloads in place after a change, keeping the list's position and the selection that still exists.
    func reload() async {
        guard !busy else { return }
        let ticket = generation
        do {
            let result = try await fetch()
            guard generation == ticket else { return }
            message = nil
            rows = result
            if found == nil { marked.formIntersection(result.map(\.id)) } else { searchDeeply() }
            if case .photos(nil) = location { countPhotoFolders(ticket) }
        } catch {
            if generation == ticket { message = "Couldn’t open \(location.title). \(error.localizedDescription)" }
        }
    }
    // Pictures and Others need a look at every image, so their counts arrive after the list.
    private func countPhotoFolders(_ ticket: UUID) {
        Task {
            let counts = await PhotosAccess.splitCounts()
            guard generation == ticket, case .photos(nil) = location else { return }
            rows = rows.map { row in
                var row = row
                if row.id == PhotoFolder.pictures.id { row.note = PhotosAccess.itemCount(counts.pictures) }
                if row.id == PhotoFolder.others.id { row.note = PhotosAccess.itemCount(counts.others) }
                return row
            }
        }
    }
    func refresh(restoreScrollTo: ScrollRestore? = nil) async {
        let ticket = UUID()
        generation = ticket
        busy = true
        rows = []
        visibleRowIDs.removeAll()
        pendingScrollTarget = nil
        marked.removeAll()
        message = nil
        archivePasswordPrompt = nil
        defer { if generation == ticket { busy = false } }
        do {
            let result = try await fetch()
            if generation == ticket {
                rows = result
                if let restoreScrollTo, listed.contains(where: { $0.id == restoreScrollTo.rowID }) {
                    pendingScrollTarget = restoreScrollTo
                }
            }
            if case .photos(nil) = location, generation == ticket { countPhotoFolders(ticket) }
        } catch let pwError as ArchivePasswordError {
            if generation == ticket {
                message = pwError.localizedDescription
                if case let .archive(ref, _) = location {
                    archivePasswordPrompt = (ref.url, ref.parent, pwError.localizedDescription)
                }
            }
        } catch {
            if generation == ticket { message = "Couldn’t open \(location.title). \(error.localizedDescription)" }
        }
    }
}

@main
struct NewexplorerApp: App {
    var body: some Scene { WindowGroup { ExplorerView() } }
}

struct ExplorerView: View {
    @StateObject private var first = Pane(label: "A")
    @StateObject private var second = Pane(label: "B")
    @StateObject private var tabs = ExtraTabs()
    @ObservedObject private var smbSettings = SMBSettings.shared
    @ObservedObject private var webdavSettings = WebDAVSettings.shared
    @ObservedObject private var usbBridge = USBBridgeService.shared
    @ObservedObject private var mediaSettings = MediaExportSettings.shared
    @ObservedObject private var wakeLock = ScreenWakeLock.shared
    @State private var workingWakeToken: UUID?
    @State private var showingSFTP = false
    @State private var showingUSB = false
    @StateObject private var transfers = TransferCenter()
    @StateObject private var bgOps = BackgroundOpCenter()
    @State private var picker: FilesPickerRequest?
    @State private var shelf: Shelf?
    @State private var transferStatus: String?
    @State private var notice: String?
    @State private var reportSession: ReportSession?
    @State private var reportOtherPane: Pane?
    @State private var working = false
    @State private var actionLine = ActionLine()
    @State private var receiving: Receiving?
    @State private var incomingPreview: IncomingPreview?
    @State private var incomingPreviewDiscard: [URL]?
    @State private var editingFile: TextEditorRequest?
    @State private var remoteEditWorkspace: URL?
    @State private var shareSpeed: ShareSpeedRequest?
    @State private var webdavSpeed: WebDAVSpeedRequest?
    @State private var compareRequest: PaneCompareRequest?
    @State private var batchRenameRequest: BatchRenameRequest?
    @State private var batchRenamePane: Pane?
    @State private var folderAliasSession: FolderAliasSession?
    @State private var pendingFolderAliases: [FolderAliasRequest] = []
    @State private var pickerShowing = false
    // Tab mode shows one pane at a time over the whole screen, with a tab for each pane at the bottom.
    @AppStorage("tabMode") private var tabMode = false
    @AppStorage("activeTab") private var activeTab = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    // A delete or rename that can still be undone for a few seconds.
    @State private var undoOffer: UndoOffer?
    @ObservedObject private var shortcuts = ShortcutRequests.shared
    @State private var panesStarted = false

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "rectangle.split.2x1.fill").foregroundStyle(Seaglass.accent)
                    Text("NewExplorer").font(.headline.weight(.semibold))
                    Spacer()
                    if working { ProgressView() }
                    Button { showingUSB = true } label: {
                        Image(systemName: usbBridge.isRunning ? "cable.connector.horizontal" : (usbBridge.wifiLinkActive ? "wifi" : "cable.connector"))
                            .foregroundStyle(usbBridge.connectedPeer != nil || (usbBridge.pcLinkIsWiFiOnly && usbBridge.wifiLinkReady) ? .green : (usbBridge.isRunning || usbBridge.wifiLinkActive ? Seaglass.accent : .secondary))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("USB Cable Mode")
                    .accessibilityIdentifier("usb-mode-button")
                    Button { tabMode.toggle() } label: {
                        Image(systemName: tabMode ? "rectangle.split.1x2" : "rectangle.on.rectangle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(tabMode ? "Show both panes" : "Show one pane with tabs")
                    .accessibilityIdentifier("view-mode")
                    Menu {
                        Text("Version " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
                        Menu("SMB engine: \(smbSettings.engine.shortTitle)") {
                            ForEach(SMBEngine.allCases) { option in
                                Button {
                                    smbSettings.engine = option
                                } label: {
                                    if smbSettings.engine == option {
                                        Label(option.title, systemImage: "checkmark")
                                    } else {
                                        Text(option.title)
                                    }
                                }
                                .accessibilityIdentifier("smb-engine-\(option.rawValue)")
                            }
                        }
                        .accessibilityIdentifier("smb-engine-menu")
                        Menu("WebDAV mode: \(webdavSettings.mode.shortTitle)") {
                            ForEach(WebDAVTransportMode.allCases) { option in
                                Button {
                                    webdavSettings.mode = option
                                } label: {
                                    if webdavSettings.mode == option {
                                        Label(option.title, systemImage: "checkmark")
                                    } else {
                                        Text(option.title)
                                    }
                                }
                                .accessibilityIdentifier("webdav-mode-\(option.rawValue)")
                            }
                        }
                        .accessibilityIdentifier("webdav-mode-menu")
                        Toggle("Convert HEIC photos to JPEG on Windows shares", isOn: $mediaSettings.convertHEICToJPEGForShares)
                            .accessibilityIdentifier("heic-to-jpeg-toggle")
                        Toggle("Keep screen awake during transfers", isOn: $wakeLock.enabled)
                            .accessibilityIdentifier("keep-screen-awake-toggle")
                        Button("Quick SFTP transfer…") { showingSFTP = true }
                        Button("Clear temporary transfer files") {
                            working = true
                            Task {
                                defer { working = false }
                                do { try await FileActions.clearTemporaryFiles(); notice = "Temporary transfer files cleared." }
                                catch { notice = error.localizedDescription }
                            }
                        }.disabled(transfers.running || shareSpeed != nil || webdavSpeed != nil || bgOps.running)
                    } label: { Image(systemName: "gearshape").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }.disabled(working)
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .seaglassSurface()
                .padding(.horizontal, 8)
                // One layout for both modes: panes A and B stay the same views and only move and resize,
                // so switching between two panes and tabs, and between tabs, springs smoothly with a tap.
                // Both panes stay loaded, so each tab keeps its folder and scroll position. Inactive tabs move
                // off-screen inside the clipped area, so they never overlap or catch taps on the active pane.
                GeometryReader { area in
                    paneArea(size: area.size)
                }
                .disabled(working)
                .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: activeTab)
                .sensoryFeedback(.impact(flexibility: .solid, intensity: 0.8), trigger: tabMode)
                // Bars slide up from the bottom when they appear and slide away when they finish.
                VStack(alignment: .leading, spacing: 8) {
                    if let snapshot = usbBridge.pcTransfer { USBPCTransferBar(snapshot: snapshot).transition(Motion.bar(reduceMotion)) }
                    if bgOps.running { BackgroundOpBar(center: bgOps).transition(Motion.bar(reduceMotion)) }
                    if let offer = undoOffer {
                        UndoBar(offer: offer) { undo(offer) }.transition(Motion.bar(reduceMotion))
                    }
                    if transfers.running { TransferBar(center: transfers).transition(Motion.bar(reduceMotion)) }
                    else if let status = transferStatus {
                        HStack {
                            Text(status)
                            Spacer()
                            Button("OK") { transferStatus = nil }
                        }.font(.footnote).padding(.horizontal, 16).transition(Motion.bar(reduceMotion))
                    }
                    else if let shelf {
                        HStack {
                            Label("\(shelf.items.count) selected for \(shelf.move ? "moving" : "copying")",
                                  systemImage: shelf.move ? "scissors" : "doc.on.clipboard")
                                .contentTransition(.numericText())
                            Spacer()
                            Button("Clear") { self.shelf = nil }
                        }.font(.footnote).padding(.horizontal, 16).transition(Motion.bar(reduceMotion))
                    }
                }
                .animation(Motion.spring(reduceMotion), value: usbBridge.pcTransfer != nil)
                .animation(Motion.spring(reduceMotion), value: bgOps.running)
                .animation(Motion.spring(reduceMotion), value: transfers.running)
                .animation(Motion.spring(reduceMotion), value: transferStatus)
                .animation(Motion.spring(reduceMotion), value: shelf?.items.count)
                .animation(Motion.spring(reduceMotion), value: undoOffer?.id)
                if tabMode {
                    HStack {
                        PaneTabs(first: first, second: second, active: $activeTab)
                        Menu {
                            Button("New tab") { activeTab = tabs.add().index }
                            ForEach(tabs.entries) { entry in
                                Button("Tab " + String(entry.index + 1)) { activeTab = entry.index }
                            }
                            if activeTab >= 2 {
                                Button("Close current tab", role: .destructive) {
                                    let old = activeTab
                                    activeTab = 0
                                    tabs.remove(old)
                                }
                            }
                        } label: {
                            Label(activeTab >= 2 ? "Tab " + String(activeTab + 1) : "Tabs", systemImage: "rectangle.on.rectangle")
                        }
                    }.padding(.trailing, 10)
                }
            }.padding(.vertical, 6)
        }
        .background(Seaglass.canvas.ignoresSafeArea())
        .tint(Seaglass.accent)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { expireUndo() }
        }
        .onChange(of: working) { _, isWorking in
            if isWorking {
                if workingWakeToken == nil { workingWakeToken = wakeLock.acquire() }
            } else {
                if let token = workingWakeToken {
                    wakeLock.release(token)
                    workingWakeToken = nil
                }
                // Other work (a speed test, a sync) also sets `working`; a file action waiting for it goes next.
                actionLine.wake()
            }
        }
        .task {
            async let a: Void = first.start(); async let b: Void = second.start(); _ = await (a, b)
            panesStarted = true
        }
        // A Shortcut or Siri asked to open a favorite location: it opens in the pane in front once the panes are ready.
        .onChange(of: panesStarted) { _, _ in openShortcutRequest() }
        .onChange(of: shortcuts.favorite) { _, _ in openShortcutRequest() }
        .task {
            if activeTab >= 2 && !tabs.entries.contains(where: { $0.index == activeTab }) { activeTab = 0 }
            for tab in tabs.entries { await tab.pane.start() }
        }
        .sheet(isPresented: $showingSFTP, onDismiss: { Task { await reloadPanes(showing: [.appFiles]) } }) { SFTPBrowser() }
        .sheet(item: $picker, onDismiss: {
            pickerShowing = false
            presentFolderAliases()
        }) { request in
            FilesPicker(mode: request.mode) { urls in
                picker = nil
                if let task = request.pane.finishPicking(urls, mode: request.mode) {
                    Task {
                        await task.value
                        pendingFolderAliases.append(contentsOf: request.pane.takeFolderAliases())
                        presentFolderAliases()
                    }
                }
            }
        }
        .conflictQuestion(transfers)
        // Files from other apps: Open in or Copy to Newexplorer, or a file opened from Files.
        .onOpenURL { url in
            if receiving == nil { receiving = Receiving(urls: [url]) }
            else if receiving?.urls.contains(url) == false { receiving?.urls.append(url) }
        }
        .sheet(item: $receiving) { item in
            let previewable = Incoming.previewableURLs(item.urls)
            let archiveURL = Incoming.browsableArchive(item.urls)
            SaveToView(urls: item.urls, choices: saveChoices(for: item.urls), transfers: transfers,
                       preview: previewable.isEmpty ? nil : { previewIncoming(item.urls, previewable: previewable) },
                       browseArchive: archiveURL.map { url in { browseIncomingArchive(url) } },
                       save: { saveIncoming(item.urls, to: $0) },
                       cancel: { Incoming.discard(item.urls); receiving = nil })
        }
        .fullScreenCover(item: $incomingPreview, onDismiss: {
            if let discarded = incomingPreviewDiscard {
                transfers.whenIdle { Incoming.discard(discarded) }
                incomingPreviewDiscard = nil
            }
        }) { preview in
            ViewerView(request: preview.request, other: currentActivePane, transfers: transfers)
        }
        .alert("NewExplorer", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK") { notice = nil }
        } message: { Text(notice ?? "") }
        .sheet(item: $reportSession) { session in
            ReportView(session: session, otherPane: reportOtherPane ?? second, transfers: transfers) {
                await reloadScannedPanes(for: session.roots)
            }
        }
        .sheet(item: $editingFile, onDismiss: {
            if let ws = remoteEditWorkspace {
                Files.releaseWorkspace(ws)
                try? Files.fm.removeItem(at: ws)
                remoteEditWorkspace = nil
            }
        }) { TextEditorSheet(request: $0) }
        .sheet(item: $shareSpeed) { ShareSpeedSheet(request: $0) }
        .sheet(item: $webdavSpeed) { WebDAVSpeedSheet(request: $0) }
        .sheet(item: $compareRequest) { req in
            PaneCompareSheet(request: req, transfers: transfers) { items, fromPane, toPane in
                send(items, from: fromPane, to: toPane)
            }
        }
        .sheet(item: $batchRenameRequest) { req in
            BatchRenameSheet(request: req) { changes in
                executeBatchRename(changes, in: req.location, pane: batchRenamePane)
            }
        }
        .sheet(item: $folderAliasSession, onDismiss: { presentFolderAliases() }) { FolderAliasSheet(session: $0) }
        .sheet(isPresented: $showingUSB) {
            USBModeSheet { paneLabel, session in
                let targetPane = paneLabel == "B" ? second : first
                if tabMode { activeTab = paneLabel == "B" ? 1 : 0 }
                Task { await targetPane.open(.webdav(session, "/")) }
            }
        }
        .onAppear {
            usbBridge.registerPaneProvider { [first, second] in
                var out: [USBPaneFolderSnapshot] = []
                for (id, label, pane) in [("pane_a", "Pane A", first), ("pane_b", "Pane B", second)] {
                    if case let .folder(grant, url) = pane.location, !pane.location.isAppFiles {
                        out.append(USBPaneFolderSnapshot(id: id, title: "\(label) · \(pane.location.title)", url: url, grant: grant))
                    }
                }
                return out
            }
        }
    }

    private func presentFolderAliases() {
        guard !pickerShowing, picker == nil, folderAliasSession == nil, !pendingFolderAliases.isEmpty else { return }
        let requests = pendingFolderAliases
        pendingFolderAliases = []
        folderAliasSession = FolderAliasSession(requests: requests)
    }

    private func openShortcutRequest() {
        guard panesStarted, let id = shortcuts.favorite else { return }
        shortcuts.favorite = nil
        guard let item = FavoriteLocations.shared.items.first(where: { $0.id == id }) else {
            notice = "That favorite location is no longer saved."
            return
        }
        let pane = currentActivePane
        Task { await pane.openFavorite(item) }
    }
    private var currentActivePane: Pane {
        guard tabMode else { return first }
        if activeTab == 1 { return second }
        if let tab = tabs.entries.first(where: { $0.index == activeTab }) { return tab.pane }
        return first
    }

    private var allTabTargets: [SendTarget] {
        [SendTarget(id: "A", label: "Tab 1", pane: first),
         SendTarget(id: "B", label: "Tab 2", pane: second)]
        + tabs.entries.map { SendTarget(id: String($0.index + 1), label: "Tab \($0.index + 1)", pane: $0.pane) }
    }

    private func paneArea(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            placedPane(first, label: "A", index: 0, size: size)
            placedPane(second, label: "B", index: 1, size: size)
            if tabMode {
                ForEach(tabs.entries) { entry in
                    placedPane(entry.pane, label: String(entry.index + 1), index: entry.index, size: size)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .animation(Motion.bouncy(reduceMotion), value: tabMode)
        .animation(Motion.bouncy(reduceMotion), value: activeTab)
    }

    private func placedPane(_ model: Pane, label: String, index: Int, size: CGSize) -> some View {
        // Keep inactive panes off-screen without toggling opacity, allowsHitTesting, or
        // accessibilityHidden: on iOS 26 SwiftUI, transitioning those modifiers from hidden to
        // visible re-wraps icon-only Buttons around orphaned child Images (parent == nil),
        // breaking hit-testing on the active tab.
        let place: CGRect = Self.paneFrame(index: index, active: activeTab, tabMode: tabMode, size: size)
        return pane(model, label: label)
            .frame(width: place.width, height: place.height)
            .offset(x: place.minX, y: place.minY)
    }

    /// Where a pane sits. With two panes, A and B share the screen (side by side when it is wide,
    /// one above the other otherwise); in tab mode each tab fills it, with earlier tabs off to the
    /// left and later ones off to the right.
    nonisolated static func paneFrame(index: Int, active: Int, tabMode: Bool, size: CGSize, gap: CGFloat = 8) -> CGRect {
        if tabMode {
            return CGRect(x: tabOffset(index: index, active: active, width: size.width + 40), y: 0, width: size.width, height: size.height)
        }
        if index > 1 { return CGRect(x: size.width + 40, y: 0, width: size.width, height: size.height) }
        if size.width > size.height {
            let half: CGFloat = max((size.width - gap) / 2, 0)
            return CGRect(x: index == 0 ? 0 : half + gap, y: 0, width: half, height: size.height)
        }
        let half: CGFloat = max((size.height - gap) / 2, 0)
        return CGRect(x: 0, y: index == 0 ? 0 : half + gap, width: size.width, height: half)
    }
    /// Where a tab sits: the active one on screen, earlier ones to the left and later ones to the right.
    nonisolated static func tabOffset(index: Int, active: Int, width: CGFloat) -> CGFloat {
        index == active ? 0 : (index < active ? -width : width)
    }

    private func pane(_ model: Pane, label: String) -> some View {
        let other = model === first ? second : first
        let otherLabel = model === first ? "B" : "A"
        let targets: [SendTarget] = tabMode
            ? allTabTargets.filter { $0.pane !== model }
            : [SendTarget(id: otherLabel, label: "Pane " + otherLabel, pane: other)]
        return PaneView(pane: model, other: other, targets: targets, transfers: transfers, label: label, canPaste: shelf != nil,
                        canTestSpeed: !transfers.running && !working && shareSpeed == nil && webdavSpeed == nil,
                        testSpeed: { server, path in
                            guard !transfers.running, !working, shareSpeed == nil, webdavSpeed == nil else { return }
                            shareSpeed = ShareSpeedRequest(server: server, path: path)
                        },
                        testWebDAVSpeed: { session, path in
                            guard !transfers.running, !working, shareSpeed == nil, webdavSpeed == nil else { return }
                            webdavSpeed = WebDAVSpeedRequest(session: session, path: path)
                        },
                        openUSB: { showingUSB = true },
                        renameAlias: { request in
                            pendingFolderAliases.append(request)
                            presentFolderAliases()
                        },
                        pick: { pickerShowing = true; picker = FilesPickerRequest(mode: $0, pane: model) },
                        copy: { move in
                            shelf = Shelf(from: model.location, items: model.listed.filter { model.marked.contains($0.id) }, move: move,
                                          homes: model.found == nil ? [:] : model.homes)
                            transferStatus = nil
                        },
                        paste: { transfer(into: model) },
                        scan: { scan(model, other: other) },
                        comparePanes: { compareRequest = PaneCompareRequest(left: model, right: other) },
                        batchRename: { rows in
                            batchRenamePane = model
                            batchRenameRequest = BatchRenameRequest(entries: rows, allSiblings: model.rows.map(\.name), location: model.location)
                        },
                        send: { items, target in send(items, from: model, to: target) },
                        receive: { items, source in send(items, from: source, to: model) },
                        archive: { archive($0, extract: $1, pane: model, password: $2) },
                        compress: { compress($0, named: $1, pane: model) },
                        createFile: { createAndEditTextFile($0, pane: model) },
                        editText: { openTextEditor($0, at: $1) },
                        exportSCAD: { exportSCAD($0, format: $1, pane: model) },
                        action: { edit($0, pane: model) })
    }

    private func executeBatchRename(_ changes: [(entry: Entry, target: String)], in location: Location, pane: Pane?) {
        guard !working, !changes.isEmpty else { return }
        working = true
        transferStatus = nil
        Task {
            defer { working = false }
            do {
                let count = try await BatchRenameExecutor.execute(changes, at: location)
                pane?.setSelecting(false)
                await reloadPanes(showing: [location])
                transferStatus = "Renamed \(count) \(count == 1 ? "item" : "items")."
            } catch {
                await reloadPanes(showing: [location])
                notice = error.localizedDescription
            }
        }
    }

    private func previewIncoming(_ allURLs: [URL], previewable: [URL]) {
        receiving = nil
        let grants = previewable.map(FolderGrant.init)
        let entries = previewable.map(Incoming.entry(for:))
        incomingPreviewDiscard = allURLs
        let preview = IncomingPreview(request: ViewerRequest(items: entries, start: 0, source: .selectedFiles(grants), outcome: ViewerOutcome()),
                                      inboxURLs: allURLs)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            incomingPreview = preview
        }
    }

    private func browseIncomingArchive(_ url: URL) {
        receiving = nil
        let target = currentActivePane
        Task {
            do {
                if Incoming.isInbox(url) {
                    let tempFolder = try Files.workspace()
                    do {
                        let moved = tempFolder.appendingPathComponent(try safeName(url.lastPathComponent))
                        try Files.fm.moveItem(at: url, to: moved)
                        await target.open(.archive(ArchiveRef(url: moved, parent: target.location, temporaryWorkspace: tempFolder), ""))
                    } catch {
                        try? Files.fm.removeItem(at: tempFolder)
                        throw error
                    }
                } else {
                    let grant = FolderGrant(url)
                    await target.open(.archive(ArchiveRef(url: grant.url, parent: .selectedFiles([grant])), ""))
                }
            } catch {
                Incoming.discard([url])
                notice = error.localizedDescription
            }
        }
    }

    // Where a received file can go: App files, and each pane's location that accepts it.
    private func saveChoices(for urls: [URL]) -> [SaveChoice] {
        var choices = [SaveChoice(title: "App files", symbol: "iphone", location: .appFiles)]
        let panes = [("A", first), ("B", second)] + tabs.entries.map { (String($0.index + 1), $0.pane) }
        for (label, pane) in panes where pane.message == nil && accepts(pane.location, urls) {
            choices.append(SaveChoice(title: "Pane \(label) · \(pane.location.title)", symbol: pane.location.symbol, location: pane.location))
        }
        return choices
    }
    private func accepts(_ location: Location, _ urls: [URL]) -> Bool {
        switch location {
        case .folder: return !location.isAppFiles
        case let .place(place): return Places.shared.hasRoot(place)
        case .share, .sftp, .webdav: return true
        case .photos:
            return urls.allSatisfy { url in
                UTType(filenameExtension: url.pathExtension).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false
            }
        case .selectedFiles, .archive: return false
        }
    }
    private func saveIncoming(_ urls: [URL], to destination: Location) {
        guard shareSpeed == nil, webdavSpeed == nil else { return }
        receiving = nil
        let grants = urls.map(FolderGrant.init)
        transferStatus = nil
        transfers.start(urls.map(Incoming.entry(for:)), from: .selectedFiles(grants), to: destination, move: false) { report in
            // iOS's own copies in the Inbox go once saved; a file opened from Files stays where it is.
            if report.failure == nil && !report.cancelled && !report.stopped { Incoming.discard(urls) }
            transferStatus = summary(report, move: false, to: destination)
            if let failure = report.failure { notice = failure }
            Task { await reloadPanes(showing: [destination, .appFiles]) }
        }
    }

    // Reloads, in place, only the panes that show one of the changed locations.
    private func reloadPanes(showing locations: [Location]) async {
        let keys = locations.reduce(into: Set<String>()) { $0.formUnion($1.spotKeys) }
        for pane in [first, second] + tabs.entries.map(\.pane) where !keys.isDisjoint(with: pane.location.spotKeys) { await pane.reload() }
    }
    private func reloadScannedPanes(for roots: [ScanRoot]) async {
        for pane in [first, second] + tabs.entries.map(\.pane) {
            switch pane.location.base {
            case .place:
                await pane.reload()
            case let .folder(_, url):
                if roots.contains(where: { Files.samePath(url, $0.url) || Files.isInside(url, $0.url) || Files.isInside($0.url, url) }) {
                    await pane.reload()
                }
            default:
                break
            }
        }
    }
    private func summary(_ report: TransferCenter.Report, move: Bool, to destination: Location) -> String {
        var parts = ["\(move ? "Moved" : "Copied") \(report.done) to \(destination.title)"]
        if report.done > 0, let rate = report.averageBytesPerSecond {
            parts.append(TransferRate.speedText(rate) + " avg")
        }
        if report.skipped > 0 { parts.append("skipped \(report.skipped)") }
        if report.cancelled { parts.append("cancelled") }
        if report.stopped { parts.append("stopped") }
        return parts.joined(separator: " · ")
    }
    private func transfer(into pane: Pane) {
        guard shareSpeed == nil, webdavSpeed == nil, let selection = shelf else { return }
        shelf = nil
        let destination = pane.location
        transferStatus = nil
        transfers.start(selection.items, from: selection.from, homes: selection.homes, to: destination, move: selection.move) { report in
            if shelf == nil {
                if report.failure == nil && !report.cancelled && !report.stopped { shelf = nil }
                // Only the unfinished items stay on the clipboard, so Paste carries on from there.
                else { shelf = selection.remaining(after: report.finished) }
            }
            transferStatus = summary(report, move: selection.move, to: destination)
            if let failure = report.failure { notice = failure }
            Task { await reloadPanes(showing: selection.move ? [destination, selection.from] + selection.homes.values : [destination]) }
        }
    }
    private func send(_ items: [Entry], from source: Pane, to target: Pane) {
        guard shareSpeed == nil, webdavSpeed == nil, !items.isEmpty else { return }
        let origin = source.location, destination = target.location
        transferStatus = nil
        transfers.start(items, from: origin, homes: source.found == nil ? [:] : source.homes, to: destination, move: false) { report in
            transferStatus = summary(report, move: false, to: destination)
            if let failure = report.failure { notice = failure }
            Task { await reloadPanes(showing: [destination]) }
        }
    }
    private func edit(_ action: FileAction, pane: Pane) {
        let location = pane.location
        switch action {
        case let .delete(items):
            stageDelete(items, at: location)
        case let .rename(entry, name):
            run(action, at: location) { done in
                guard done, name != entry.name else { return }
                // Undo renames it back. The renamed item keeps everything but its name.
                let renamed = Entry(id: name, name: name, isFolder: entry.isFolder, bytes: entry.bytes, date: entry.date,
                                    isPhoto: entry.isPhoto, placeRole: entry.placeRole)
                offerUndo(UndoOffer(text: "Renamed to “\(name)”", undo: { run(.rename(renamed, entry.name), at: location) }))
            }
        default:
            run(action, at: location)
        }
    }
    // Runs a file action at a fixed location, after any action already running, then reloads the panes showing it.
    private func run(_ action: FileAction, at location: Location, then finished: (@MainActor (Bool) -> Void)? = nil) {
        Task {
            await actionLine.turn { working }
            working = true
            transferStatus = nil
            defer {
                working = false
                actionLine.wake()
            }
            var done = false
            do {
                if let note = try await FileActions.perform(action, at: location) { notice = note }
                done = true
            } catch { notice = error.localizedDescription }
            if case .delete = action { shelf = nil }
            await reloadPanes(showing: [location])
            finished?(done)
        }
    }
    // A delete waits a few seconds with Undo offered; its rows are hidden meanwhile. It's done at once when
    // another undo is offered or the app goes to the background.
    private func stageDelete(_ items: [Entry], at location: Location) {
        guard !items.isEmpty else { return }
        let ids = Set(items.map(\.id))
        let panes = [first, second] + tabs.entries.map(\.pane)
        for pane in panes { pane.hidePending(ids, at: location) }
        let text = items.count == 1 ? "Deleting “\(items[0].name)”" : "Deleting \(items.count) items"
        offerUndo(UndoOffer(text: text, symbol: "trash",
                            undo: { for pane in panes { pane.showPending(ids, at: location) } },
                            expire: {
                                run(.delete(items), at: location) { _ in
                                    for pane in panes { pane.showPending(ids, at: location) }
                                }
                            }))
    }
    private func offerUndo(_ offer: UndoOffer) {
        if let previous = undoOffer {
            undoOffer = nil
            previous.expire()
        }
        undoOffer = offer
        Task {
            try? await Task.sleep(nanoseconds: UInt64(UndoOffer.seconds * 1_000_000_000))
            expireUndo(offer.id)
        }
    }
    private func expireUndo(_ id: UUID? = nil) {
        guard let offer = undoOffer, id == nil || offer.id == id else { return }
        undoOffer = nil
        offer.expire()
    }
    private func undo(_ offer: UndoOffer) {
        guard undoOffer?.id == offer.id else { return }
        undoOffer = nil
        offer.undo()
    }
    private func createAndEditTextFile(_ name: String, pane: Pane) {
        guard !working else { return }
        working = true
        transferStatus = nil
        let location = pane.location
        Task {
            defer { working = false }
            do {
                if case let .sftp(session, path) = location {
                    let normalized = try PlainTextFile.normalizedNewName(name)
                    try await FileActions.perform(.createFile(normalized), at: location)
                    await reloadPanes(showing: [location])
                    let entry = Entry(id: normalized, name: normalized, isFolder: false, bytes: 0, date: Date())
                    working = false
                    openRemoteSFTPTextEditor(entry, session: session, path: path, location: location)
                    return
                }
                if case let .webdav(session, path) = location {
                    let normalized = try PlainTextFile.normalizedNewName(name)
                    try await FileActions.perform(.createFile(normalized), at: location)
                    await reloadPanes(showing: [location])
                    let entry = Entry(id: normalized, name: normalized, isFolder: false, bytes: 0, date: Date())
                    working = false
                    openRemoteWebDAVTextEditor(entry, session: session, path: path, location: location)
                    return
                }
                let created = try await FileActions.createTextFile(named: name, at: location)
                await reloadPanes(showing: [location])
                editingFile = TextEditorRequest(url: created.url, keep: created.keep) {
                    Task { await reloadPanes(showing: [location]) }
                }
            } catch { notice = error.localizedDescription }
        }
    }
    private func openTextEditor(_ row: Entry, at location: Location) {
        if case let .sftp(session, path) = location {
            openRemoteSFTPTextEditor(row, session: session, path: path, location: location)
            return
        }
        if case let .webdav(session, path) = location {
            openRemoteWebDAVTextEditor(row, session: session, path: path, location: location)
            return
        }
        Task {
            guard let spot = container(of: row, in: location) else { return }
            let (folder, keep) = spot
            let url = folder.appendingPathComponent(row.name)
            editingFile = TextEditorRequest(url: url, keep: keep) {
                Task { await reloadPanes(showing: [location]) }
            }
        }
    }
    private func openRemoteWebDAVTextEditor(_ row: Entry, session: WebDAVSession, path: String, location: Location) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let ws = try Files.workspace()
                Files.protectWorkspace(ws)
                let local = ws.appendingPathComponent(try safeName(row.name))
                let remotePath = session.child(path, try safeName(row.name))
                do {
                    try await session.downloadFile(atPath: remotePath, to: local, knownSize: row.bytes)
                } catch {
                    Files.releaseWorkspace(ws)
                    try? Files.fm.removeItem(at: ws)
                    throw error
                }
                remoteEditWorkspace = ws
                editingFile = TextEditorRequest(url: local, keep: nil, displayName: row.name, remoteSave: { updatedURL in
                    try await session.uploadFile(at: updatedURL, toPath: remotePath, replacing: true)
                }, onSaved: {
                    Task { await reloadPanes(showing: [location]) }
                })
            } catch {
                notice = error.localizedDescription
            }
        }
    }
    private func openRemoteSFTPTextEditor(_ row: Entry, session: SFTPSession, path: String, location: Location) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let ws = try Files.workspace()
                Files.protectWorkspace(ws)
                let local = ws.appendingPathComponent(try safeName(row.name))
                let remotePath = session.child(path, try safeName(row.name))
                do {
                    try await session.downloadFile(atPath: remotePath, to: local)
                } catch {
                    Files.releaseWorkspace(ws)
                    try? Files.fm.removeItem(at: ws)
                    throw error
                }
                remoteEditWorkspace = ws
                editingFile = TextEditorRequest(url: local, keep: nil, displayName: row.name, remoteSave: { updatedURL in
                    try await session.uploadFile(at: updatedURL, toPath: remotePath, replacing: true)
                }, onSaved: {
                    Task { await reloadPanes(showing: [location]) }
                })
            } catch {
                notice = error.localizedDescription
            }
        }
    }
    @MainActor private func scan(_ pane: Pane, other: Pane) {
        let roots: [ScanRoot]
        var missingTopLevel: String?
        switch pane.location {
        case let .folder(grant, url):
            roots = [ScanRoot(label: "", grant: grant, url: url)]
        case let .place(place):
            roots = Places.shared.scanRoots(for: place)
            if !Places.shared.hasRoot(place) { missingTopLevel = place.title }
            guard !roots.isEmpty else {
                notice = "Open the top of \(place.title) or add app folders before checking for duplicates."
                return
            }
        default:
            return
        }
        let title = pane.location.title
        var scannedResult: ScanReport?
        bgOps.start(title: "Checking \(title)…", work: {
            let scanned = try await Task.detached {
                try ScanReport.scan(roots)
            }.value
            scannedResult = scanned
        }, onSuccess: {
            if let scannedResult {
                reportOtherPane = other
                reportSession = ReportSession(title: title, roots: roots, missingTopLevelTitle: missingTopLevel, initial: scannedResult)
            }
        }, onFailure: { msg in
            notice = msg
        })
    }
    // The folder that holds a row's file, for actions that write next to it.
    @MainActor private func container(of row: Entry, in location: Location) -> (URL, AnyObject)? {
        switch location {
        case let .folder(grant, url): return (url, grant)
        case let .place(place):
            guard row.placeRole == .rootItem, let root = Places.shared.root(place) else { return nil }
            return (root.url, root)
        default: return nil
        }
    }
    private func archive(_ row: Entry, extract: Bool, pane: Pane, password: String = "") {
        let location = pane.location
        guard let spot = container(of: row, in: location) else { return }
        let (folder, keep) = spot
        bgOps.start(title: (extract ? "Extracting " : "Compressing ") + row.name, work: {
            try await Task.detached {
                try Task.checkCancellation()
                try withExtendedLifetime(keep) {
                    let item = folder.appendingPathComponent(row.name)
                    if row.inCloud { try? Files.fm.startDownloadingUbiquitousItem(at: item) }
                    if extract { try ArchiveTools.extract(item, password: password) } else { _ = try Files.zip(item) }
                }
            }.value
        }, onSuccess: {
            Task { await reloadPanes(showing: [location]) }
        }, onFailure: { msg in
            notice = msg
        })
    }
    private func compress(_ rows: [Entry], named name: String, pane: Pane) {
        guard let row = rows.first else { return }
        let location = pane.location
        guard let spot = container(of: row, in: location),
              rows.allSatisfy({ $0.placeRole == nil || $0.placeRole == .rootItem }) else {
            notice = "Only items stored in this folder can be put in a ZIP here."
            return
        }
        let (folder, keep) = spot
        bgOps.start(title: "Compressing \(rows.count) \(rows.count == 1 ? "item" : "items")…", work: {
            try await Task.detached {
                try Task.checkCancellation()
                try withExtendedLifetime(keep) {
                    _ = try Files.zip(rows.map { folder.appendingPathComponent($0.name) }, named: name, in: folder)
                }
            }.value
        }, onSuccess: {
            pane.setSelecting(false)
            Task { await reloadPanes(showing: [location]) }
        }, onFailure: { msg in
            notice = msg
        })
    }
    private func exportSCAD(_ row: Entry, format: SCADExportFormat, pane: Pane) {
        let location = pane.location
        guard let spot = container(of: row, in: location) else { return }
        let (folder, keep) = spot
        let cancel = try? CADCancellation()
        var exportedName: String?
        bgOps.start(title: "Exporting \(row.name) as .\(format.fileExtension)…", onCancel: {
            cancel?.cancel()
        }, work: {
            let saved = try await Task.detached(priority: .userInitiated) {
                let item = folder.appendingPathComponent(row.name)
                return try SCADDocument.exportBeside(sourceURL: item, keep: keep, format: format, cancellation: cancel)
            }.value
            exportedName = saved.lastPathComponent
        }, onSuccess: {
            Task { await reloadPanes(showing: [location]) }
            if let exportedName { notice = "Exported “\(exportedName)”." }
        }, onFailure: { msg in
            notice = msg
        })
    }
}

// A change that can be undone for a few seconds from the bar at the bottom.
struct UndoOffer: Identifiable {
    static let seconds = 5.0
    let id = UUID()
    let text: String
    var symbol = "arrow.uturn.backward"
    let undo: @MainActor () -> Void
    var expire: @MainActor () -> Void = {}
}

struct UndoBar: View {
    let offer: UndoOffer
    let undo: () -> Void
    var body: some View {
        HStack {
            Label(offer.text, systemImage: offer.symbol).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Undo", action: undo).fontWeight(.semibold).accessibilityIdentifier("undo-bar-button")
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .seaglassSurface()
        .padding(.horizontal, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: offer.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("undo-bar")
    }
}

// An empty folder or search: a large quiet symbol over the message, like the system's empty screens.
struct EmptyStateLabel: View {
    let symbol: String
    let text: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Seaglass.accent.opacity(0.7))
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowSeparator(.hidden)
    }
}

struct PaneView: View {
    @Namespace private var viewerZoom
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var pane: Pane
    @ObservedObject var places = Places.shared
    @ObservedObject var shares = SavedShares.shared
    @ObservedObject var sftpServers = SavedSFTPServers.shared
    @ObservedObject var webdavServers = SavedWebDAVServers.shared
    @ObservedObject var other: Pane
    let targets: [SendTarget]
    @ObservedObject var transfers: TransferCenter
    let label: String
    let canPaste: Bool
    let canTestSpeed: Bool
    let testSpeed: (Share, String) -> Void
    let testWebDAVSpeed: (WebDAVSession, String) -> Void
    let openUSB: () -> Void
    let renameAlias: (FolderAliasRequest) -> Void
    let pick: (FilesPickerMode) -> Void
    // true for Cut, false for Copy.
    let copy: (Bool) -> Void
    let paste, scan: () -> Void
    let comparePanes: () -> Void
    let batchRename: ([Entry]) -> Void
    let send: ([Entry], Pane) -> Void
    // Rows dropped here from another pane: what they are and the pane they came from.
    let receive: ([Entry], Pane) -> Void
    let archive: (Entry, Bool, String) -> Void
    let compress: ([Entry], String) -> Void
    let createFile: (String) -> Void
    let editText: (Entry, Location) -> Void
    let exportSCAD: (Entry, SCADExportFormat) -> Void
    let action: (FileAction) -> Void
    @ObservedObject var favorites = FavoriteLocations.shared
    @ObservedObject var recents = RecentFiles.shared
    @ObservedObject var layouts = PaneLayouts.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropTargeted = false
    @State private var connecting = false
    @State private var prefill: SavedShare?
    @State private var connectingSFTP = false
    @State private var sftpPrefill: SavedSFTPServer?
    @State private var connectingWebDAV = false
    @State private var webdavPrefill: SavedWebDAVServer?
    @State private var viewing: ViewerRequest?
    @State private var viewerOutcome: ViewerOutcome?
    @State private var info: InfoRequest?
    @State private var sharing: SharedFile?
    @State private var shareTemporary: URL?
    @State private var decrypting: Entry?
    @State private var archivePassword = ""
    @State private var archiveBrowsePassword = ""
    @State private var zipNaming = false
    @State private var zipName = ""
    @State private var newName = ""
    @State private var renaming: Entry?
    @State private var naming = false
    @State private var creatingFile = false
    @State private var newFileName = ""
    @State private var deleteTargets: [Entry] = []
    @State private var downloading: String?
    @State private var highlightedRowID: String?
    @State private var highlightTask: Task<Void, Never>?

    private var local: Bool { if case .folder = pane.location { return true }; return false }
    private var photoLocation: Bool { if case .photos = pane.location { return true }; return false }
    // The Photos folder list itself, before a folder is opened.
    private var photosTop: Bool { if case .photos(nil) = pane.location { return true }; return false }
    private var archiveLocation: Bool { pane.location.isArchive }
    private var isShare: Bool { if case .share = pane.location { return true }; return false }
    private var isSFTP: Bool { if case .sftp = pane.location { return true }; return false }
    private var isWebDAV: Bool { if case .webdav = pane.location { return true }; return false }
    private func selectable(_ row: Entry) -> Bool { !(photosTop && row.isFolder) }
    private var currentPlace: Place? { if case let .place(place) = pane.location { return place }; return nil }
    // Under a row's name: its note, then for files and photos the date and time, then a file's size.
    private func caption(_ row: Entry) -> String? {
        var parts: [String] = []
        if let note = row.note { parts.append(note) }
        if !row.isFolder, let date = row.date { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if !row.isFolder, !row.isPhoto, let size = row.bytes { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    private var selectedRows: [Entry] { pane.listed.filter { pane.marked.contains($0.id) } }
    // The folder a search result is in; nil for rows of this folder.
    private func home(_ row: Entry) -> Location? { pane.found == nil ? nil : pane.homes[row.id] }
    private func base(_ row: Entry) -> Location { home(row) ?? pane.location }
    // In a NewExplorer Companion folder on a PC, the PC makes the thumbnails.
    private func remoteThumbnail(_ row: Entry) -> RemoteThumbnailSource? {
        guard !row.isFolder, case let .webdav(session, folder) = base(row), session.capabilities.supportsThumbnails else { return nil }
        return RemoteThumbnailSource(session: session, path: session.child(folder, row.name))
    }
    private func open(_ location: Location, fromRowID: String? = nil) {
        Task { await pane.open(location, fromRowID: fromRowID) }
    }
    private func choose(_ mode: FilesPickerMode) {
        pane.query = ""
        pick(mode)
    }
    // The folder a row's file is in, so Send isn't offered into that same folder.
    private func sourceFolder(_ row: Entry) -> URL? {
        switch base(row) {
        case .photos, .archive, .share, .sftp, .webdav: return nil
        default: return base(row).fileURL(for: row)?.deletingLastPathComponent()
        }
    }
    // A ticked row sends every ticked row, like dragging does; otherwise just that row.
    private func sendRows(for row: Entry) -> [Entry] {
        (marked(row) ? selectedRows : [row]).filter { selectable($0) && $0.placeRole != .unavailable }
    }
    private func sendTargets(for row: Entry) -> [SendTarget] {
        guard selectable(row), row.placeRole != .unavailable else { return [] }
        let folder = sourceFolder(row)
        let origin = base(row)
        return targets.filter { target in
            target.pane.message == nil && !target.pane.busy
                && SendRule.allows(target.pane.location, sourceFolder: folder, origin: origin)
        }
    }
    private func restoreScroll(using proxy: ScrollViewProxy) {
        guard let target = pane.pendingScrollTarget, !pane.busy else { return }
        guard pane.listed.contains(where: { $0.id == target.rowID }) else { return }
        pane.consumePendingScrollTarget(target.token)
        let anchor: UnitPoint = target.highlight ? .center : .top
        proxy.scrollTo(target.rowID, anchor: anchor)
        DispatchQueue.main.async {
            proxy.scrollTo(target.rowID, anchor: anchor)
            if target.highlight {
                withAnimation(.easeIn(duration: 0.15)) {
                    highlightedRowID = target.rowID
                }
                highlightTask?.cancel()
                highlightTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.45)) {
                        if highlightedRowID == target.rowID { highlightedRowID = nil }
                    }
                }
            }
        }
    }
    private var canCreateTextFile: Bool {
        if local || isSFTP || isWebDAV { return true }
        if let place = currentPlace { return places.hasRoot(place) }
        return false
    }
    private func canEditText(_ row: Entry) -> Bool {
        guard !row.isFolder, !row.inCloud, PlainTextFile.canEdit(row.name),
              (row.bytes ?? 0) <= Int64(PlainTextFile.maxBytes) else { return false }
        switch base(row) {
        case .folder, .sftp, .webdav: return true
        case .place: return row.placeRole == .rootItem
        default: return false
        }
    }
    // Extract and Create ZIP write next to the item, so they need a folder on disk.
    private func writesNext(to row: Entry) -> Bool {
        home(row) == nil && (local || (currentPlace != nil && row.placeRole == .rootItem))
    }
    private func connectSaved(_ item: SavedShare) {
        Task {
            do {
                if try await pane.connect(item) == false {
                    prefill = item
                    connecting = true
                }
            } catch {
                pane.info = "Couldn’t connect to \(item.title). \(error.localizedDescription)"
            }
        }
    }
    private func connectSavedSFTP(_ item: SavedSFTPServer) {
        Task {
            do {
                if try await pane.connectSFTP(item) == false {
                    sftpPrefill = item
                    connectingSFTP = true
                }
            } catch {
                pane.info = "Couldn’t connect to \(item.title). \(error.localizedDescription)"
            }
        }
    }
    private func connectSavedWebDAV(_ item: SavedWebDAVServer) {
        Task {
            do {
                if try await pane.connectWebDAV(item) == false {
                    webdavPrefill = item
                    connectingWebDAV = true
                }
            } catch {
                pane.info = "Couldn’t connect to \(item.title). \(error.localizedDescription)"
            }
        }
    }

    @ViewBuilder private var locationChoices: some View {
        ForEach(Place.allCases, id: \.self) { place in
            Button(place.title, systemImage: place.symbol) { open(.place(place)) }
                .accessibilityIdentifier("place-\(place.rawValue)-" + label)
        }
        Button("Open a folder in this pane", systemImage: "folder") { choose(.folder) }
            .accessibilityIdentifier("choose-folder-" + label)
        Button("Browse Files locations", systemImage: "externaldrive") { choose(.files) }
            .accessibilityIdentifier("browse-files-" + label)
        Button("Open Photos", systemImage: "photo.on.rectangle") { open(.photos(nil)) }
            .accessibilityIdentifier("open-photos-" + label)
        Button("Connect to Windows", systemImage: "network") { prefill = nil; connecting = true }
            .accessibilityIdentifier("connect-windows-" + label)
        Button("Connect to SFTP / SSH", systemImage: "server.rack") { sftpPrefill = nil; connectingSFTP = true }
            .accessibilityIdentifier("connect-sftp-" + label)
        Button("Connect to WebDAV / Companion", systemImage: "globe") { webdavPrefill = nil; connectingWebDAV = true }
            .accessibilityIdentifier("connect-webdav-" + label)
        Button("Connect via USB Cable", systemImage: "cable.connector") { openUSB() }
            .accessibilityIdentifier("connect-usb-" + label)
        ForEach(shares.all) { item in
            Button(item.title, systemImage: "externaldrive.connected.to.line.below") { connectSaved(item) }
        }
        ForEach(sftpServers.all) { item in
            Button(item.title, systemImage: "server.rack") { connectSavedSFTP(item) }
        }
        ForEach(webdavServers.all) { item in
            Button(item.title, systemImage: "globe") { connectSavedWebDAV(item) }
        }
    }

    private var settingsButton: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }

    @ViewBuilder private var emptyRows: some View {
        if !pane.query.isEmpty {
            EmptyStateLabel(symbol: "magnifyingglass", text: "No matches for “\(pane.query)”.")
            Button("Clear search") { pane.query = "" }
        } else if pane.location.isAppFiles {
            locationChoices
            if !pane.rows.isEmpty {
                Button("Show hidden files") { pane.showHidden = true }
            }
        } else if !pane.rows.isEmpty {
            Button("Show hidden files") { pane.showHidden = true }
        } else if photoLocation {
            EmptyStateLabel(symbol: "photo.on.rectangle", text: "No photos or videos are available to NewExplorer.")
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited { settingsButton }
        } else if currentPlace != nil {
            EmptyView()
        } else if local {
            EmptyStateLabel(symbol: "folder", text: "No files were returned for this folder. Files may show additional locations.")
            Button("Browse Files locations", systemImage: "externaldrive") { choose(.files) }
                .accessibilityIdentifier("browse-empty-" + label)
            Button("Open another folder", systemImage: "folder") { choose(.folder) }
        } else {
            EmptyStateLabel(symbol: "folder", text: "This folder is empty.")
        }
    }
    // The pane is split into three parts because one `body` this long is past the type checker's limit on iOS 18.
    private var paneStack: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Menu {
                    // The main places first, above a divider.
                    Section {
                        ForEach(Place.allCases, id: \.self) { place in
                            Button(place.title, systemImage: place.symbol) { open(.place(place)) }
                                .accessibilityIdentifier("place-\(place.rawValue)-" + label)
                        }
                        Button("Open Photos", systemImage: "photo.on.rectangle") { open(.photos(nil)) }
                            .accessibilityIdentifier("open-photos-" + label)
                        Button("Connect to Windows", systemImage: "network") { prefill = nil; connecting = true }
                            .accessibilityIdentifier("connect-windows-" + label)
                        Button("Connect to SFTP / SSH", systemImage: "server.rack") { sftpPrefill = nil; connectingSFTP = true }
                            .accessibilityIdentifier("connect-sftp-" + label)
                        Button("Connect to WebDAV / Companion", systemImage: "globe") { webdavPrefill = nil; connectingWebDAV = true }
                            .accessibilityIdentifier("connect-webdav-" + label)
                        Button("Connect via USB Cable", systemImage: "cable.connector") { openUSB() }
                            .accessibilityIdentifier("connect-usb-" + label)
                    }
                    Section {
                        Button("App files", systemImage: "iphone") { open(.appFiles) }
                        if let name = pane.savedFolderName {
                            Button("Reopen \(name)", systemImage: "bookmark") {
                                Task { await pane.reopenFolder() }
                            }
                        }
                        Button("Open a folder in this pane", systemImage: "folder") { choose(.folder) }
                            .accessibilityIdentifier("choose-folder-" + label)
                        Button("Browse Files locations", systemImage: "externaldrive") { choose(.files) }
                            .accessibilityIdentifier("browse-files-" + label)
                    }
                    Menu("Favorite locations") {
                        Button("Add current location") {
                            do { try favorites.add(from: pane) } catch { pane.info = error.localizedDescription }
                        }.disabled(pane.favoriteSpot == nil)
                        ForEach(favorites.items) { item in
                            Button(item.title) { Task { await pane.openFavorite(item) } }
                        }
                        if !favorites.items.isEmpty {
                            Menu("Remove favorite") {
                                ForEach(favorites.items) { item in
                                    Button(item.title, role: .destructive) { favorites.remove(item) }
                                }
                            }
                        }
                    }
                    if !recents.items.isEmpty {
                        Menu("Recent files") {
                            ForEach(recents.items) { item in
                                Button(item.name + " · " + item.folder.title) { openRecent(item) }
                            }
                            Divider()
                            Button("Clear recent files", role: .destructive) { recents.clear() }
                        }
                        .accessibilityIdentifier("recent-files-" + label)
                    }
                    if !shares.all.isEmpty || !sftpServers.all.isEmpty || !webdavServers.all.isEmpty {
                        Section {
                            ForEach(shares.all) { item in
                                Button(item.title, systemImage: "externaldrive.connected.to.line.below") { connectSaved(item) }
                            }
                            ForEach(sftpServers.all) { item in
                                Button(item.title, systemImage: "server.rack") { connectSavedSFTP(item) }
                            }
                            ForEach(webdavServers.all) { item in
                                Button(item.title, systemImage: "globe") { connectSavedWebDAV(item) }
                            }
                        }
                    }
                } label: {
                    // A bigger icon with a visible border, so it reads as a button.
                    HStack(spacing: 3) {
                        Image(systemName: pane.location.symbol).font(.title3)
                        Text(label).font(.caption2.weight(.bold)).monospacedDigit()
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Seaglass.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .menuOrder(.fixed)
                .accessibilityLabel("Pane \(label) location").accessibilityValue(pane.location.title)
                AddressBar(crumbs: pane.location.crumbs) { open($0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { pane.setSelecting(!pane.selecting) } label: {
                    Image(systemName: pane.selecting ? "checkmark.circle.fill" : "checkmark.circle")
                }.accessibilityLabel(pane.selecting ? "Stop selecting in pane \(label)" : "Select items in pane \(label)")
                .accessibilityIdentifier("select-mode-" + label)
                Button { Task { await pane.goBack() } } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!pane.canGoBack)
                .accessibilityLabel("Back")
                .accessibilityIdentifier("nav-back-" + label)
                Button { Task { await pane.goToParent() } } label: {
                    Image(systemName: "arrow.up")
                }
                .disabled(pane.location.parent == nil)
                .accessibilityLabel("Parent folder")
                Menu {
                    if pane.canGoForward {
                        Button("Forward", systemImage: "chevron.right") { Task { await pane.goForward() } }
                    }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await pane.refresh() } }
                    if case let .share(server, path) = pane.location {
                        Button("SMB speed test…", systemImage: "speedometer") { testSpeed(server, path) }
                            .disabled(!canTestSpeed || pane.busy)
                    }
                    if case let .webdav(session, path) = pane.location {
                        Button("WebDAV speed test…", systemImage: "speedometer") { testWebDAVSpeed(session, path) }
                            .disabled(!canTestSpeed || pane.busy)
                    }
                    Button("Compare with \(other.location.title)…", systemImage: "arrow.left.arrow.right.square") {
                        comparePanes()
                    }
                    .disabled(pane.busy || other.busy || pane.message != nil || other.message != nil
                              || pane.location.isFileSelection || other.location.isFileSelection || photosTop)
                    .accessibilityIdentifier("compare-panes-" + label)
                    Toggle("Show hidden files", isOn: $pane.showHidden)
                    Toggle("Grid view", systemImage: "square.grid.3x3", isOn: Binding(
                        get: { layouts.isGrid(label) },
                        set: { layouts.setGrid($0, for: label) }
                    ))
                    .accessibilityIdentifier("grid-view-" + label)
                    if !photosTop {
                        Menu {
                            ForEach(pane.sortKeys, id: \.self) { key in
                                let order = pane.sortOrder
                                Button { pane.sort(by: key) } label: {
                                    if key == order.key { Label(key.title + " · " + key.direction(reversed: order.reversed), systemImage: "checkmark") }
                                    else { Text(key.title) }
                                }.accessibilityIdentifier("sort-\(key.rawValue)-" + label)
                            }
                            if !photoLocation {
                                Divider()
                                Toggle("Folders on top", isOn: Binding(
                                    get: { pane.sortOrder.foldersFirst },
                                    set: { pane.setFoldersFirst($0) }
                                ))
                                .accessibilityIdentifier("sort-folders-first-" + label)
                            }
                            Divider()
                            Button(photoLocation ? "Use as default for Photos" : "Use as default for all folders",
                                   systemImage: "checkmark.circle") {
                                pane.applySortAsDefault(clearOverrides: true)
                            }
                            .accessibilityIdentifier("sort-set-default-" + label)
                            if pane.hasFolderSortOverride {
                                Button(photoLocation ? "Reset album to default" : "Reset folder to default",
                                       systemImage: "arrow.uturn.backward") {
                                    pane.resetFolderSort()
                                }
                                .accessibilityIdentifier("sort-reset-folder-" + label)
                            }
                        } label: { Label("Sort by", systemImage: "arrow.up.arrow.down") }
                    }
                    Button("Select visible items") { pane.selecting = true; pane.marked = Set(pane.listed.filter(selectable).map(\.id)) }
                    Button("Clear selection") { pane.marked.removeAll() }
                    if !photoLocation && !pane.location.isFileSelection && !archiveLocation {
                        Button("Batch rename selected…", systemImage: "character.cursor.ibeam") {
                            batchRename(selectedRows)
                        }
                        .disabled(selectedRows.isEmpty || pane.found != nil)
                        .accessibilityIdentifier("batch-rename-" + label)
                    }
                    if local || currentPlace != nil {
                        Button("Compress selected items…", systemImage: "archivebox") {
                            let rows = selectedRows
                            zipName = rows.count == 1 ? rows[0].name + ".zip" : "Archive.zip"
                            zipNaming = true
                        }.disabled(selectedRows.isEmpty || pane.found != nil)
                    }
                    if !photoLocation && !pane.location.isFileSelection && !archiveLocation {
                        Button("New folder", systemImage: "folder.badge.plus") {
                            renaming = nil
                            newName = ""
                            naming = true
                        }
                        if canCreateTextFile {
                            Button("New text file", systemImage: "doc.badge.plus") {
                                newFileName = ""
                                creatingFile = true
                            }
                        }
                    }
                    Button("Delete selected…", systemImage: "trash", role: .destructive) {
                        deleteTargets = pane.deleteTargets(forContextRow: nil)
                    }.disabled(selectedRows.isEmpty || pane.location.isFileSelection || archiveLocation || pane.found != nil)
                    if local || currentPlace != nil {
                        Button("Find duplicates and empty folders", systemImage: "magnifyingglass") { scan() }
                    }
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Pane options")
            }.padding(.horizontal, 10).padding(.vertical, 8)
            .background(Seaglass.accent.opacity(0.055))
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search this location", text: $pane.query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                if !pane.query.isEmpty { Button { pane.query = "" } label: { Image(systemName: "xmark.circle.fill") } }
                if DeepSearch.supports(pane.location) {
                    Button { pane.deepSearch.toggle() } label: {
                        Label("Subfolders", systemImage: pane.deepSearch ? "checkmark.square.fill" : "square")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Search subfolders too")
                    .accessibilityValue(pane.deepSearch ? "On" : "Off")
                    .accessibilityIdentifier("deep-search-" + label)
                }
                if DeepSearch.supportsContentSearch(pane.location) {
                    Button { pane.contentSearch.toggle() } label: {
                        Image(systemName: pane.contentSearch ? "doc.text.magnifyingglass" : "doc.text")
                            .foregroundStyle(pane.contentSearch ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Search inside text files")
                    .accessibilityValue(pane.contentSearch ? "On" : "Off")
                    .accessibilityIdentifier("content-search-" + label)
                }
            }.font(.subheadline).padding(.horizontal, 12).padding(.vertical, 6)
            if pane.busy { Spacer(); ProgressView(); Spacer() }
            else if let message = pane.message {
                List {
                    Text(message).font(.callout)
                    if photoLocation && PHPhotoLibrary.authorizationStatus(for: .readWrite) == .denied {
                        settingsButton
                    }
                    if case let .archive(ref, _) = pane.location, ref.url.pathExtension.lowercased() == "7z" {
                        Button("Enter archive password…") {
                            archiveBrowsePassword = ""
                            pane.archivePasswordPrompt = (ref.url, ref.parent, message)
                        }
                    }
                    Button("Try again") { Task { await pane.refresh() } }
                    if let place = currentPlace {
                        Button("Open the top of \(place.title) again") { choose(.placeRoot(place)) }
                    } else if archiveLocation, let parent = pane.location.parent {
                        Button("Go back") { open(parent) }
                    } else if !photoLocation {
                        Button("Choose a folder again") { choose(.folder) }
                        Button("Browse Files locations") { choose(.files) }
                    }
                }.listStyle(.plain)
            } else {
                ScrollViewReader { proxy in
                    List {
                        if let warning = pane.bookmarkWarning { Text(warning).font(.footnote) }
                        if let info = pane.info { Text(info).font(.footnote) }
                        if let place = currentPlace, pane.found == nil { placeHeader(place) }
                        if pane.searching {
                            HStack {
                                Text(pane.contentSearch ? "Searching files and contents…" : "Searching subfolders…")
                                Spacer()
                                ProgressView()
                            }.font(.footnote).foregroundStyle(.secondary)
                        } else if let found = pane.found, !found.isEmpty {
                            Text(found.count >= DeepSearch.limit ? "Showing the first \(DeepSearch.limit) matches in this folder and its subfolders."
                                                                 : "\(found.count) \(found.count == 1 ? "match" : "matches") in this folder and its subfolders.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if pane.listed.isEmpty && !pane.searching { emptyRows }
                        if grid {
                            // Grid view: rows of cells, so the list still loads only what's in view.
                            ForEach(gridChunks) { chunk in
                                HStack(alignment: .top, spacing: 8) {
                                    ForEach(chunk.rows) { row in cell(row) }
                                    ForEach(0..<(Self.gridColumns - chunk.rows.count), id: \.self) { _ in
                                        Color.clear.frame(maxWidth: .infinity)
                                    }
                                }
                                .id(chunk.id)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                                .listRowBackground(Color.clear)
                            }
                        } else {
                            ForEach(pane.listed) { row in rowView(row) }
                        }
                        if case .photos(.some) = pane.location, !pane.photosComplete {
                            if pane.query.isEmpty {
                                Button { Task { await pane.loadMorePhotos() } } label: {
                                    HStack {
                                        Text("Show more photos")
                                        if pane.loadingMore { Spacer(); ProgressView() }
                                    }
                                }.disabled(pane.loadingMore).accessibilityIdentifier("show-more-" + label)
                            } else {
                                // A search covers the whole folder, so the rest of it is loaded first.
                                Button { Task { await pane.loadAllPhotos() } } label: {
                                    HStack {
                                        Text(pane.loadingMore ? "Searching all photos…" : "Search all photos")
                                        if pane.loadingMore { Spacer(); ProgressView() }
                                    }
                                }.disabled(pane.loadingMore).accessibilityIdentifier("search-all-" + label)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable { await pane.reload() }
                    .animation(Motion.quick(reduceMotion), value: pane.selecting)
                    .animation(Motion.quick(reduceMotion), value: grid)
                    .sensoryFeedback(.selection, trigger: pane.marked)
                    .onAppear { restoreScroll(using: proxy) }
                    .onChange(of: pane.pendingScrollTarget) { _, _ in restoreScroll(using: proxy) }
                    .onDisappear { highlightTask?.cancel() }
                }
                .transition(.opacity)
            }
            Divider()
            HStack(spacing: 16) {
                Button { copy(false) } label: { Label(selectedRows.isEmpty ? "Copy" : "Copy \(selectedRows.count)", systemImage: "doc.on.doc") }
                    .disabled(selectedRows.isEmpty).accessibilityIdentifier("copy-" + label)
                Button { copy(true) } label: { Label("Cut", systemImage: "scissors") }
                    .disabled(selectedRows.isEmpty || !Transfer.canMove(from: pane.location)).accessibilityIdentifier("cut-" + label)
                sendBarButton
                Spacer()
                Button { paste() } label: { Label("Paste here", systemImage: "doc.on.clipboard") }
                    .disabled(!canPaste || pane.busy || pane.message != nil || pane.location.isFileSelection || archiveLocation)
                    .accessibilityIdentifier("paste-" + label)
            }.font(.subheadline.weight(.semibold)).padding(10)
        }
    }
    // Send in the bottom bar: the ticked rows go to the other pane, or to the pane picked from the menu.
    @ViewBuilder private var sendBarButton: some View {
        let first = selectedRows.first { selectable($0) && $0.placeRole != .unavailable }
        let sending = first.map { sendRows(for: $0) } ?? []
        let destinations = first.map { sendTargets(for: $0) } ?? []
        if destinations.count > 1 {
            Menu {
                ForEach(destinations) { target in
                    Button("\(target.label) · \(target.pane.location.addressText)", systemImage: target.pane.location.symbol) {
                        send(sending, target.pane)
                    }
                }
            } label: { Label("Send", systemImage: "paperplane") }
            .disabled(sending.isEmpty)
            .accessibilityIdentifier("send-" + label)
        } else {
            Button {
                if let only = destinations.first { send(sending, only.pane) }
            } label: { Label("Send", systemImage: "paperplane") }
            .disabled(sending.isEmpty || destinations.isEmpty)
            .accessibilityIdentifier("send-" + label)
        }
    }
    private var framedPane: some View {
        paneStack
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Seaglass.panel)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.primary.opacity(0.10)).allowsHitTesting(false) }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Seaglass.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, 6)
        // A folder's rows fade in once loaded, instead of appearing all at once.
        .animation(Motion.quick(reduceMotion), value: pane.busy)
        // Rows dragged from the other pane are sent here, like Send to.
        .dropDestination(for: String.self) { tokens, _ in
            receiveDrop(tokens)
        } isTargeted: { targeted in
            dropTargeted = targeted
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, photoLocation, !pane.busy,
                  pane.message != nil || pane.rows.isEmpty else { return }
            Task { await pane.refresh() }
        }
    }
    var body: some View {
        framedPane
        .fullScreenCover(item: $viewing, onDismiss: {
            if viewerOutcome?.downloaded == true || viewerOutcome?.modified == true { Task { await pane.reload() } }
            viewerOutcome = nil
        }) { request in
            viewer(request)
        }
        .sheet(item: $info) { InfoView($0) }
        .sheet(item: $sharing, onDismiss: {
            if let temporary = shareTemporary {
                Files.releaseWorkspace(temporary)
                try? Files.fm.removeItem(at: temporary)
            }
            shareTemporary = nil
        }) { ActivityView(items: [$0.url]).presentationDetents([.medium, .large]) }
        .alert("Compress selected items", isPresented: $zipNaming) {
            TextField("ZIP name", text: $zipName)
            Button("Cancel", role: .cancel) { }
            Button("Create ZIP") { compress(selectedRows, zipName) }
                .disabled(zipName.trimmingCharacters(in: .whitespaces).isEmpty)
        } message: { Text("One ZIP with the \(selectedRows.count) selected items is made in this folder.") }
        .sheet(item: $renaming) { row in
            ItemRenameSheet(name: row.name) { action(.rename(row, $0)) }
        }
        .alert("New folder", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) { }
            Button("Save") { action(.createFolder(newName.trimmingCharacters(in: .whitespacesAndNewlines))) }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("New text file", isPresented: $creatingFile) {
            TextField("File name (e.g. notes.txt or printer.cfg)", text: $newFileName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) { }
            Button("Create") { createFile(newFileName) }
                .disabled(newFileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Adds .txt when no file extension is entered.")
        }
        .onChange(of: places.revision) { _, _ in
            if currentPlace != nil { Task { await pane.reload() } }
        }
        .confirmationDialog(
            deleteTargets.count == 1 ? "Delete “\(deleteTargets[0].name)”?" : "Delete \(deleteTargets.count) selected items?",
            isPresented: Binding(get: { !deleteTargets.isEmpty }, set: { if !$0 { deleteTargets = [] } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                let targets = deleteTargets
                deleteTargets = []
                action(.delete(targets))
            }
            Button("Cancel", role: .cancel) { deleteTargets = [] }
        } message: {
            Text(photoLocation ? "Deleting from Photos also deletes the items from iCloud Photos and synced devices. Photos controls recovery in Recently Deleted." : "Files and folders will be permanently removed from this location. Check your selection before continuing.")
        }
        .alert("Extract archive", isPresented: Binding(get: { decrypting != nil }, set: { if !$0 { decrypting = nil } }), presenting: decrypting) { row in
            SecureField("Password", text: $archivePassword)
            Button("Extract") { archive(row, true, archivePassword); archivePassword = "" }
            Button("Cancel", role: .cancel) { archivePassword = "" }
        }
        .alert("Archive password", isPresented: Binding(get: { pane.archivePasswordPrompt != nil }, set: { if !$0 { pane.archivePasswordPrompt = nil } })) {
            SecureField("Password", text: $archiveBrowsePassword)
            Button("Open") {
                if let prompt = pane.archivePasswordPrompt {
                    let pw = archiveBrowsePassword
                    archiveBrowsePassword = ""
                    pane.archivePasswordPrompt = nil
                    open(.archive(ArchiveRef(url: prompt.url, parent: prompt.parent, password: pw), ""))
                }
            }
            Button("Cancel", role: .cancel) {
                archiveBrowsePassword = ""
                pane.archivePasswordPrompt = nil
            }
        } message: {
            Text(pane.archivePasswordPrompt?.message ?? "Enter the password to open this archive.")
        }
        .sheet(isPresented: $connecting) { ConnectionView(prefill: prefill) { server in open(.share(server, "/")) } }
        .sheet(isPresented: $connectingSFTP) {
            SFTPConnectionSheet(prefill: sftpPrefill) { session in
                open(.sftp(session, session.homePath))
            }
        }
        .sheet(isPresented: $connectingWebDAV) {
            WebDAVConnectionSheet(prefill: webdavPrefill) { session in
                open(.webdav(session, "/"))
            }
        }
    }
    private func toggle(_ id: String) {
        if !pane.marked.insert(id).inserted { pane.marked.remove(id) }
    }

    // MARK: Rows, grid cells, swipe actions, drag and drop

    static let gridColumns = 3
    private var grid: Bool { layouts.isGrid(label) }
    private struct GridChunk: Identifiable {
        let id: String
        let rows: [Entry]
    }
    private var gridChunks: [GridChunk] {
        let rows = pane.listed
        return stride(from: 0, to: rows.count, by: Self.gridColumns).map { start in
            let part = Array(rows[start..<min(start + Self.gridColumns, rows.count)])
            return GridChunk(id: part[0].id, rows: part)
        }
    }
    private func marked(_ row: Entry) -> Bool { pane.selecting && pane.marked.contains(row.id) }
    private func tap(_ row: Entry) {
        if pane.selecting && selectable(row) { toggle(row.id) } else { activate(row) }
    }
    @ViewBuilder private func thumbnail(_ row: Entry, side: CGFloat) -> some View {
        if row.isPhoto { PhotoThumbnail(id: row.id, name: row.name, side: side) }
        else { FileThumbnail(row: row, url: row.isFolder ? nil : base(row).fileURL(for: row), remote: remoteThumbnail(row), side: side) }
    }
    // The viewer zooms out of this thumbnail and back into it.
    private func zoomThumbnail(_ row: Entry, side: CGFloat) -> some View {
        thumbnail(row, side: side)
            .matchedTransitionSource(id: row.id, in: viewerZoom) { $0.clipShape(Thumbnail.shape(side)) }
    }
    @ViewBuilder private func rowView(_ row: Entry) -> some View {
        HStack {
            if pane.selecting && selectable(row) {
                Button { toggle(row.id) } label: {
                    Image(systemName: pane.marked.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel("Select \(row.name)").buttonStyle(.borderless)
                .transition(Motion.bar(reduceMotion, edge: .leading))
            }
            Button { tap(row) } label: {
                HStack(spacing: 12) {
                    thumbnail(row, side: Thumbnail.rowSide)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).foregroundStyle(.primary).lineLimit(2)
                        if let caption = caption(row) { Text(caption).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    // The separator lines up with the names, not the thumbnails.
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    Spacer()
                    if downloading == row.id { ProgressView() }
                    else if row.inCloud { Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary).accessibilityLabel("Not downloaded") }
                    if row.isFolder { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("item-" + label + "-" + row.name)
        }
        .id(row.id)
        .listRowBackground(Seaglass.accent.opacity(highlightedRowID == row.id ? 0.16 : marked(row) ? 0.10 : 0))
        .onAppear { pane.rowAppeared(row.id) }
        .onDisappear { pane.rowDisappeared(row.id) }
        .contextMenu { menu(for: row) } preview: { preview(row) }
        .swipeActions(edge: .leading, allowsFullSwipe: false) { swipeSend(row) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { swipeTrailing(row) }
        .onDrag { dragItem(for: row) }
    }
    @ViewBuilder private func cell(_ row: Entry) -> some View {
        Button { tap(row) } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    zoomThumbnail(row, side: Thumbnail.gridSide)
                    if pane.selecting && selectable(row) {
                        Image(systemName: pane.marked.contains(row.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(pane.marked.contains(row.id) ? Seaglass.accent : Color.white)
                            .shadow(color: .black.opacity(0.35), radius: 2)
                            .padding(4)
                            .contentTransition(.symbolEffect(.replace))
                            .accessibilityLabel("Select \(row.name)")
                    }
                }
                Text(row.name)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if downloading == row.id { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity)
            .padding(6)
            .background(Seaglass.accent.opacity(highlightedRowID == row.id ? 0.16 : marked(row) ? 0.14 : 0),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("item-" + label + "-" + row.name)
        .onAppear { pane.rowAppeared(row.id) }
        .onDisappear { pane.rowDisappeared(row.id) }
        .contextMenu { menu(for: row) } preview: { preview(row) }
        .onDrag { dragItem(for: row) }
    }
    // The long-press preview: a large thumbnail with the name and details.
    private func preview(_ row: Entry) -> some View {
        VStack(spacing: 12) {
            thumbnail(row, side: 220)
            VStack(spacing: 2) {
                Text(row.name).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                if let caption = caption(row) { Text(caption).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .padding(20)
        .frame(width: 280)
    }
    // Swipe right: send to the other pane. Swipe left: delete (asked first, then undoable) and Info.
    @ViewBuilder private func swipeSend(_ row: Entry) -> some View {
        let destinations = sendTargets(for: row)
        if let target = destinations.first(where: { $0.pane === other }) ?? destinations.first {
            Button { send([row], target.pane) } label: { Label("Send", systemImage: "paperplane") }
                .tint(Seaglass.accent)
        }
    }
    @ViewBuilder private func swipeTrailing(_ row: Entry) -> some View {
        if home(row) == nil && !pane.location.isFileSelection && !archiveLocation && selectable(row) && (row.placeRole ?? .rootItem) == .rootItem {
            Button { deleteTargets = pane.deleteTargets(forContextRow: row) } label: { Label("Delete", systemImage: "trash") }
                .tint(.red)
        }
        if row.placeRole != .unavailable {
            Button { info = MediaInfo.request(for: row, in: base(row)) } label: { Label("Info", systemImage: "info.circle") }
                .tint(.gray)
        }
    }
    // Dragging a ticked row takes all ticked rows; otherwise just that row.
    private func dragItem(for row: Entry) -> NSItemProvider {
        let rows = (marked(row) ? selectedRows : [row]).filter { selectable($0) && $0.placeRole != .unavailable }
        let token = PaneDrag.begin(PaneDrag.Payload(items: rows, source: pane, folder: sourceFolder(row), origin: base(row)))
        return NSItemProvider(object: token as NSString)
    }
    private func receiveDrop(_ tokens: [String]) -> Bool {
        guard let token = tokens.first, let drag = PaneDrag.payload(for: token), drag.source !== pane,
              !drag.items.isEmpty, pane.message == nil, !pane.busy,
              SendRule.allows(pane.location, sourceFolder: drag.folder, origin: drag.origin) else { return false }
        receive(drag.items, drag.source)
        return true
    }
    // Opens a recently viewed file: its folder in this pane, then the file in the viewer.
    private func openRecent(_ item: RecentFile) {
        Task {
            await pane.openFavorite(item.folder)
            if let row = pane.shown.first(where: { $0.name == item.name && !$0.isFolder }) { activate(row) }
            else { pane.info = "“\(item.name)” is no longer in \(item.folder.title)." }
        }
    }
    // The long-press menu of a row or grid cell.
    @ViewBuilder private func menu(for row: Entry) -> some View {
                let destinations = sendTargets(for: row)
                let sending = sendRows(for: row)
                let sendTitle = sending.count > 1 ? "Send \(sending.count) to" : "Send to"
                if destinations.count == 1, let only = destinations.first {
                    Button(sendTitle + " " + only.pane.location.addressText, systemImage: "paperplane") { send(sending, only.pane) }
                } else if destinations.count > 1 {
                    Menu(sendTitle, systemImage: "paperplane") {
                        ForEach(destinations) { target in
                            Button("\(target.label) · \(target.pane.location.addressText)", systemImage: target.pane.location.symbol) {
                                send(sending, target.pane)
                            }
                        }
                    }
                }
                if !row.isFolder && selectable(row) && row.placeRole != .unavailable {
                    Button("Share", systemImage: "square.and.arrow.up") { share(row) }
                }
                if row.placeRole != .unavailable {
                    Button("Info", systemImage: "info.circle") { info = MediaInfo.request(for: row, in: base(row)) }
                }
                if canEditText(row) {
                    Button("Edit text", systemImage: "square.and.pencil") { editText(row, base(row)) }
                }
                if let folder = home(row) {
                    Button("Show in folder", systemImage: "folder") { open(folder) }
                } else if let place = currentPlace, let role = row.placeRole, role != .rootItem {
                    if role == .savedFolder || role == .unavailable {
                        Button("Rename in list", systemImage: "pencil") {
                            if let request = places.aliasRequest(for: row, in: place) { renameAlias(request) }
                        }
                        Button("Remove from list", systemImage: "minus.circle", role: .destructive) {
                            places.remove(row, from: place)
                        }
                    }
                } else if !photoLocation && !pane.location.isFileSelection && !archiveLocation {
                    Button("Rename", systemImage: "pencil") {
                        renaming = row
                    }
                }
                if home(row) == nil && !pane.location.isFileSelection && !archiveLocation && selectable(row) && (row.placeRole ?? .rootItem) == .rootItem {
                    Button("Delete…", systemImage: "trash", role: .destructive) {
                        deleteTargets = pane.deleteTargets(forContextRow: row)
                    }
                }
                if writesNext(to: row) {
                    if !row.isFolder && !row.inCloud && SCADDocument.handles(row.name) {
                        Menu("Export 3D model", systemImage: "cube.transparent") {
                            ForEach(SCADExportFormat.allCases) { format in
                                Button(format.menuTitle) { exportSCAD(row, format) }
                            }
                        }
                    }
                    if !row.isFolder && (ArchiveTools.isBrowsable(row.name) || row.name.lowercased().hasSuffix(".7z")) {
                        Button("Extract here", systemImage: "folder.badge.plus") { archive(row, true, "") }
                    }
                    if !row.isFolder && ["7z", "zip"].contains((row.name as NSString).pathExtension.lowercased()) {
                        Button("Extract with password…") { archivePassword = ""; decrypting = row }
                    }
                    Button("Create ZIP", systemImage: "archivebox") { archive(row, false, "") }
                }

    }
    // Kept out of `body`, which is near the type checker's limit.
    private func viewer(_ request: ViewerRequest) -> ViewerView {
        ViewerView(request: request, other: other, transfers: transfers, zoom: viewerZoom)
    }
    // The viewer zooms out of the tapped thumbnail (see ViewerZoom), so the cover's slide-up is replaced.
    private func present(_ request: ViewerRequest) {
        viewing = request
    }
    private func activate(_ row: Entry) {
        if let folder = home(row) {
            if row.isFolder { open(folder.subdirectory(row.name)) }
            else if !folder.isArchive && ArchiveTools.isBrowsable(row.name), let url = folder.fileURL(for: row) { openArchive(row, at: url, from: folder) }
            else if let siblings = pane.viewerSiblings(for: row) {
                // The viewer swipes through the results found in the exact same folder.
                let outcome = ViewerOutcome()
                viewerOutcome = outcome
                present(ViewerRequest(items: siblings.items, start: siblings.start, source: siblings.source, outcome: outcome))
            }
            return
        }
        if row.isFolder {
            if let place = currentPlace {
                if let next = places.location(for: row, in: place) { open(next, fromRowID: row.id) }
            } else if photosTop {
                if let folder = PhotoFolder(entry: row) { open(.photos(folder), fromRowID: row.id) }
            } else { open(pane.location.subdirectory(row.name), fromRowID: row.id) }
        } else if !photoLocation && !archiveLocation && ArchiveTools.isBrowsable(row.name), let url = pane.location.fileURL(for: row) {
            openArchive(row, at: url)
        } else if photoLocation || archiveLocation || isShare || isSFTP || isWebDAV || pane.location.fileURL(for: row) != nil {
            // The viewer swipes through the files of this list in the order shown.
            recents.note(row.name, in: pane)
            let files = pane.shown.filter { !$0.isFolder }
            let outcome = ViewerOutcome()
            viewerOutcome = outcome
            present(ViewerRequest(items: files, start: files.firstIndex { $0.id == row.id } ?? 0, source: pane.location, outcome: outcome))
        } else {
            // Files that can't be previewed here are selected instead.
            pane.selecting = true
            toggle(row.id)
        }
    }

    @ViewBuilder private func placeHeader(_ place: Place) -> some View {
        if !places.hasRoot(place) {
            Button("Open the top of \(place.title)", systemImage: place.symbol) { choose(.placeRoot(place)) }
                .accessibilityIdentifier("place-root-" + label)
        }
        Button("Add app folders", systemImage: "folder.badge.plus") { choose(.placeFolders(place)) }
            .accessibilityIdentifier("place-add-" + label)
        if !places.hasFolders(place) {
            Text("Each app’s folder is kept separate by iOS. Add the ones you want once; you can pick several together.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // Shares the file itself, or a temporary copy for Photos, archive, SFTP and Windows share items.
    private func share(_ row: Entry) {
        guard downloading == nil else { return }
        let location = pane.location
        downloading = row.id
        Task {
            defer { downloading = nil }
            do {
                let (url, temporary) = try await Transfer.localFile(row, from: home(row) ?? location)
                if let temporary { Files.protectWorkspace(temporary) }
                shareTemporary = temporary
                sharing = SharedFile(url: url)
            } catch {
                pane.info = "Couldn’t share \(row.name). \(error.localizedDescription)"
            }
        }
    }

    // An archive opens like a folder; one still in iCloud downloads first.
    private func openArchive(_ row: Entry, at url: URL, from folder: Location? = nil) {
        let parent = folder ?? pane.location
        let sourceRowID = folder == nil ? row.id : nil
        guard row.inCloud else { open(.archive(ArchiveRef(url: url, parent: parent), ""), fromRowID: sourceRowID); return }
        downloading = row.id
        Task {
            defer { downloading = nil }
            do {
                try await Task.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: url)
                    try Files.read(url) { _ in }
                }.value
                open(.archive(ArchiveRef(url: url, parent: parent), ""), fromRowID: sourceRowID)
            } catch {
                pane.info = "Couldn’t download \(row.name). \(error.localizedDescription)"
            }
        }
    }
}
