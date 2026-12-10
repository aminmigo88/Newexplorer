import AppIntents
import Foundation

// Shortcuts and Siri: open one of the favorite locations saved in the location menu.

@MainActor
final class ShortcutRequests: ObservableObject {
    static let shared = ShortcutRequests()
    // The favorite a shortcut asked for; the explorer opens it and clears this.
    @Published var favorite: UUID?
}

struct FavoriteLocationEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Favorite location"
    static var defaultQuery = FavoriteLocationQuery()
    let id: UUID
    let title: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }

    init(id: UUID, title: String) {
        self.id = id
        self.title = title
    }
}

struct FavoriteLocationQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [FavoriteLocationEntity] {
        await MainActor.run {
            FavoriteLocations.shared.items
                .filter { identifiers.contains($0.id) }
                .map { FavoriteLocationEntity(id: $0.id, title: $0.title) }
        }
    }
    func suggestedEntities() async throws -> [FavoriteLocationEntity] {
        await MainActor.run {
            FavoriteLocations.shared.items.map { FavoriteLocationEntity(id: $0.id, title: $0.title) }
        }
    }
}

struct OpenFavoriteLocationIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Favorite Location"
    static var description = IntentDescription("Opens one of your favorite locations in NewExplorer.")
    static var openAppWhenRun = true

    @Parameter(title: "Location")
    var location: FavoriteLocationEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        ShortcutRequests.shared.favorite = location.id
        return .result()
    }
}

struct NewExplorerShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenFavoriteLocationIntent(),
                    phrases: ["Open \(\.$location) in \(.applicationName)",
                              "Open a favorite location in \(.applicationName)"],
                    shortTitle: "Open Favorite",
                    systemImageName: "star")
    }
}
