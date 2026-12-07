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
    private func save() { defaults.set(try? JSONEncoder().encode(items), forKey: "favoriteLocations") }
}
