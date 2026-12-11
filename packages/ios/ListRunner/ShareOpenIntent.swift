import AppIntents
import Combine
import Foundation

// "Open ListRunner" from the share sheet's confirmation screen. This file
// is compiled into both the app and the ListRunnerShare extension: the
// extension's button carries this OpenIntent, and the system brings the
// app to the foreground to run it there (the same target-membership rule
// as the widget Quick Add intent). perform() only records the destination
// list ID; the root screen ingests any queued share first, then shows
// that list. The entity id is the destination's list UUID (the share
// snapshot's id), stable across launches by construction.

@MainActor
final class ShareOpenNavigation: ObservableObject {
    static let shared = ShareOpenNavigation()

    @Published var requestedListID: UUID?
}

struct ShareDestinationEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "List"
    static let defaultQuery = ShareDestinationQuery()

    // Destination list UUID as a string: the contract between the share
    // extension (which only knows the snapshot) and the app.
    let id: String
    @Property(title: "Name") var name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    init(listID: UUID, name: String) {
        id = listID.uuidString
        self.name = name
    }

    init(_ destination: ShareImportDestination) {
        self.init(listID: destination.id, name: destination.name)
    }

    var listID: UUID? { UUID(uuidString: id) }
}

struct ShareDestinationQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ShareDestinationEntity] {
        // The app process rehydrating this entity only needs the id; the
        // display name is not read by perform().
        identifiers.compactMap { identifier in
            UUID(uuidString: identifier).map { ShareDestinationEntity(listID: $0, name: "") }
        }
    }

    func suggestedEntities() async throws -> [ShareDestinationEntity] { [] }

    func entities(matching string: String) async throws -> [ShareDestinationEntity] { [] }
}

struct OpenSharedListIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open List in ListRunner"
    static let isDiscoverable = false

    @Parameter(title: "List")
    var target: ShareDestinationEntity

    init() {}

    init(target: ShareDestinationEntity) {
        self.target = target
    }

    func perform() async throws -> some IntentResult {
        guard let listID = target.listID else { return .result() }
        await MainActor.run { ShareOpenNavigation.shared.requestedListID = listID }
        return .result()
    }
}
