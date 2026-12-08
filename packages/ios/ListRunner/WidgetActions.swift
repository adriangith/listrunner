import AppIntents
import Combine
import Foundation
import notify
import WidgetKit

enum WidgetRefresh {
    static func listsChanged() {
        WidgetCenter.shared.reloadTimelines(ofKind: ShoppingWidgetKind.checklist)
        WidgetCenter.shared.reloadTimelines(ofKind: ShoppingWidgetKind.lists)
    }
}

struct TickShoppingWidgetItem: AppIntent {
    static let title: LocalizedStringResource = "Tick shopping item"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "List ID") var listID: String
    @Parameter(title: "Item ID") var itemID: String
    @Parameter(title: "Item revision") var revision: String?

    init() {}

    init(listID: UUID, item: WidgetShoppingItem) {
        self.listID = listID.uuidString
        self.itemID = item.id.uuidString
        self.revision = item.statusRevision?.uuidString
    }

    func perform() async throws -> some IntentResult {
        let action = try Self.action(listID: listID, itemID: itemID, revision: revision)
        let saved: Bool
        do {
            saved = try await Self.apply(action, to: SharedShoppingStore.application())
        } catch {
            throw WidgetTickError.storeUnavailable
        }
        if saved {
            notify_post(ShoppingWidgetKind.didTickNotification)
            WidgetRefresh.listsChanged()
        }
        // WidgetKit refreshes the affected checklist after a button interaction,
        // including a harmless stale tap.
        return .result()
    }

    static func action(listID: String, itemID: String, revision: String?) throws -> WidgetItemTick {
        guard let list = UUID(uuidString: listID), let item = UUID(uuidString: itemID) else {
            throw WidgetTickError.invalidItem
        }
        let expected = revision.flatMap(UUID.init(uuidString:))
        guard revision == nil || expected != nil else { throw WidgetTickError.invalidItem }
        return WidgetItemTick(listID: list, itemID: item, expectedRevision: expected)
    }

    @MainActor
    static func apply(_ action: WidgetItemTick, to store: SharedShoppingStore) throws -> Bool {
        try store.tick(action) { Set(try store.widgetLists().map(\.id)) }
    }
}

enum WidgetTickError: Error, CustomLocalizedStringResourceConvertible {
    case invalidItem, storeUnavailable

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .invalidItem: "This item is no longer available."
        case .storeUnavailable: "ListRunner couldn’t save the tick. Open the app or try again."
        }
    }
}

@MainActor
final class WidgetNavigation: ObservableObject {
    struct Request: Equatable {
        let sequence = UUID()
        let route: ShoppingWidgetRoute
    }

    static let shared = WidgetNavigation()
    @Published private(set) var request: Request?

    func open(_ route: ShoppingWidgetRoute) {
        request = Request(route: route)
    }

    func consume(_ request: Request) {
        if self.request == request { self.request = nil }
    }
}

enum QuickAddWidgetTarget: String, AppEnum {
    case addItem
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "ListRunner screen"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.addItem: "Add item"]
}

@available(iOS 18.0, *)
struct OpenWidgetQuickAdd: OpenIntent {
    static let title: LocalizedStringResource = "Add item"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Target") var target: QuickAddWidgetTarget

    init() {}

    init(target: QuickAddWidgetTarget) { self.target = target }

    func perform() async throws -> some IntentResult {
        await WidgetNavigation.shared.open(.add(nil))
        return .result()
    }
}
