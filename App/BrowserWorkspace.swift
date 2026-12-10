import SwiftUI

@MainActor
final class ExtraTabs: ObservableObject {
    struct Tab: Identifiable {
        let index: Int
        let pane: Pane
        var id: Int { index }
    }
    @Published private(set) var entries: [Tab]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let indices = defaults.array(forKey: "extraTabs") as? [Int] ?? []
        entries = Array(Set(indices.filter { $0 >= 2 })).sorted().map { Tab(index: $0, pane: Pane(label: "extra.\($0)")) }
    }
    func add() -> Tab {
        let index = max(entries.last?.index ?? 1, defaults.integer(forKey: "lastExtraTab")) + 1
        let tab = Tab(index: index, pane: Pane(label: "extra.\(index)"))
        entries.append(tab)
        defaults.set(index, forKey: "lastExtraTab")
        defaults.set(entries.map(\.index), forKey: "extraTabs")
        Task { await tab.pane.start() }
        return tab
    }
    func remove(_ index: Int) {
        entries.removeAll { $0.index == index }
        defaults.set(entries.map(\.index), forKey: "extraTabs")
        let prefix = "savedFolder.extra.\(index)"
        for key in defaults.dictionaryRepresentation().keys where key == prefix || key.hasPrefix(prefix + ".") {
            defaults.removeObject(forKey: key)
        }
    }
}

struct FavoriteLocation: Codable, Identifiable {
    var id = UUID()
    let title: String
    let spot: PaneSpot
    let bookmark: Data?
    var pathKey: String? = nil
}

@MainActor
final class FavoriteLocations: ObservableObject {
    static let shared = FavoriteLocations()
    @Published private(set) var items: [FavoriteLocation]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: "favoriteLocations").flatMap { try? JSONDecoder().decode([FavoriteLocation].self, from: $0) } ?? []
    }
    func add(from pane: Pane) throws {
        guard let spot = pane.favoriteSpot else { return }
        var bookmark: Data?
        var pathKey: String?
        if spot.kind == .folder, case let .folder(grant, url) = pane.location {
            bookmark = try grant.bookmark()
            pathKey = url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        let item = FavoriteLocation(title: pane.location.addressText, spot: spot, bookmark: bookmark, pathKey: pathKey)
        guard !items.contains(where: { existing in
            if let pathKey {
                if let existingPath = existing.pathKey { return existingPath == pathKey }
                if existing.spot == spot, let data = existing.bookmark,
                   let (grant, _) = try? FolderGrant.restore(data) {
                    let resolved = PaneSpot.descend(grant.url, existing.spot.path).standardizedFileURL.resolvingSymlinksInPath().path
                    return resolved == pathKey
                }
                return false
            }
            return existing.spot == spot && existing.title == item.title
        }) else { return }
        items.append(item)
        save()
    }
    func remove(_ item: FavoriteLocation) { items.removeAll { $0.id == item.id }; save() }
    private func save() {
        defaults.set(try? JSONEncoder().encode(items), forKey: "favoriteLocations")
        // Siri and Shortcuts offer the favorites by name.
        NewExplorerShortcuts.updateAppShortcutParameters()
    }
}

// Files opened in the viewer lately, newest first, so they can be opened again from the location menu.
struct RecentFile: Codable, Identifiable {
    var id = UUID()
    let name: String
    let folder: FavoriteLocation
    var opened = Date()
}

@MainActor
final class RecentFiles: ObservableObject {
    static let shared = RecentFiles()
    static let limit = 15
    @Published private(set) var items: [RecentFile]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: "recentFiles").flatMap { try? JSONDecoder().decode([RecentFile].self, from: $0) } ?? []
    }
    // Notes a file opened from the folder a pane shows; places that can't be reopened later are skipped.
    func note(_ name: String, in pane: Pane) {
        guard let spot = pane.favoriteSpot else { return }
        var bookmark: Data?
        if spot.kind == .folder, case let .folder(grant, _) = pane.location { bookmark = try? grant.bookmark() }
        record(RecentFile(name: name, folder: FavoriteLocation(title: pane.location.addressText, spot: spot, bookmark: bookmark)))
    }
    func record(_ file: RecentFile) {
        items.removeAll { $0.name == file.name && $0.folder.title == file.folder.title }
        items.insert(file, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        save()
    }
    func clear() {
        items = []
        save()
    }
    private func save() { defaults.set(try? JSONEncoder().encode(items), forKey: "recentFiles") }
}

// List or grid, remembered for each pane.
@MainActor
final class PaneLayouts: ObservableObject {
    static let shared = PaneLayouts()
    @Published private(set) var grid: Set<String>
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        grid = Set(defaults.stringArray(forKey: "gridPanes") ?? [])
    }
    func isGrid(_ label: String) -> Bool { grid.contains(label) }
    func setGrid(_ on: Bool, for label: String) {
        if on { grid.insert(label) } else { grid.remove(label) }
        defaults.set(grid.sorted(), forKey: "gridPanes")
    }
}

// Rows dragged from one pane to another. The drag carries only a token; the rows stay here.
@MainActor
enum PaneDrag {
    struct Payload {
        let items: [Entry]
        let source: Pane
        // The folder the first row is in and its location, for the same Send rule as Send to.
        let folder: URL?
        let origin: Location
    }
    static let prefix = "newexplorer-pane-drag:"
    private static var current: (token: String, payload: Payload)?
    static func begin(_ payload: Payload) -> String {
        let token = prefix + UUID().uuidString
        current = (token, payload)
        return token
    }
    static func payload(for token: String) -> Payload? {
        guard let current, current.token == token else { return nil }
        return current.payload
    }
}
