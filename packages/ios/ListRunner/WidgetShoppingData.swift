import Foundation
import SwiftData

struct WidgetListDescriptor: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let rgb: UInt32?
}

struct WidgetShoppingItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let label: String
    let quantity: String
    let statusRevision: UUID?
}

struct WidgetListSummary: Identifiable, Equatable, Sendable {
    let list: WidgetListDescriptor
    let pending: Int
    var id: UUID { list.id }
}

struct WidgetShoppingSnapshot: Equatable, Sendable {
    let lists: [WidgetListSummary]
    let checklistID: UUID?
    let items: [WidgetShoppingItem]
}

enum ShoppingWidgetKind {
    static let checklist = "ListRunner.Checklist"
    static let lists = "ListRunner.YourLists"
    static let add = "ListRunner.QuickAdd"
    static let addControl = "ListRunner.QuickAddControl"
    static let didTickNotification = "com.adrianzafir.listrunner.widgets.didTick"
}

extension SharedShoppingStore {
    var widgetListsURL: URL { root.appendingPathComponent("WidgetLists.json") }

    /// Availability is app-owned; the extension does not enable destinations,
    /// read private defaults or have to load the browser's store configurations.
    func widgetLists() throws -> [WidgetListDescriptor] {
        try JSONDecoder().decode([WidgetListDescriptor].self, from: Data(contentsOf: widgetListsURL))
    }

    @discardableResult
    func publishWidgetLists(_ lists: [WidgetListDescriptor]) throws -> Bool {
        try withLock {
            if (try? widgetLists()) == lists { return false }
            try JSONEncoder().encode(lists).write(to: widgetListsURL, options: .atomic)
            return true
        }
    }

    @MainActor
    func widgetSnapshot(listID: UUID?, fallbackToFirst: Bool, maxRows: Int) throws -> WidgetShoppingSnapshot {
        // The list directory is replaced atomically and SQLite has its own
        // read isolation. A timeline must never block an app or intent save.
        let lists = try widgetLists()
        let container = try openPrepared(readOnly: true)
        let context = container.mainContext
        let added = GroceryStatus.added.rawValue
        let skipped = GroceryStatus.skipped.rawValue
        let pending = try context.fetch(FetchDescriptor<GroceryItem>(predicate: #Predicate {
            $0.statusRawValue != added && $0.statusRawValue != skipped
        }))
        var counts: [UUID: Int] = [:]
        for item in pending {
            for member in Set(item.listIDs) { counts[member, default: 0] += 1 }
        }
        let summaries = lists.map { WidgetListSummary(list: $0, pending: counts[$0.id, default: 0]) }
        let selected = listID ?? (fallbackToFirst ? lists.first?.id : nil)
        guard let selected, lists.contains(where: { $0.id == selected }) else {
            return WidgetShoppingSnapshot(lists: summaries, checklistID: nil, items: [])
        }
        let items = ShoppingLists.orderedItems(in: selected, from: pending).prefix(max(0, maxRows)).map {
            WidgetShoppingItem(id: $0.id, label: $0.name, quantity: $0.displayQuantity, statusRevision: $0.statusRevision)
        }
        return WidgetShoppingSnapshot(lists: summaries, checklistID: selected, items: items)
    }
}

enum ShoppingWidgetRoute: Equatable, Sendable {
    case lists
    case list(UUID)
    case add(UUID?)

    static let scheme = "listrunner"

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == Self.scheme, parts.user == nil, parts.password == nil,
              parts.port == nil, parts.fragment == nil, parts.query == nil else { return nil }
        let path = parts.percentEncodedPath
        let id = path.hasPrefix("/") ? UUID(uuidString: String(path.dropFirst())) : nil
        switch (parts.host, path, id) {
        case ("lists", "", _): self = .lists
        case ("lists", _, .some(let uuid)): self = .list(uuid)
        case ("add", "", _): self = .add(nil)
        case ("add", _, .some(let uuid)): self = .add(uuid)
        default: return nil
        }
    }

    var url: URL {
        switch self {
        case .lists: URL(string: "\(Self.scheme)://lists")!
        case .list(let id): URL(string: "\(Self.scheme)://lists/\(id.uuidString)")!
        case .add(nil): URL(string: "\(Self.scheme)://add")!
        case .add(.some(let id)): URL(string: "\(Self.scheme)://add/\(id.uuidString)")!
        }
    }
}
