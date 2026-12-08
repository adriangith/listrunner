import AppIntents
import OSLog
import SwiftUI
import UIKit
import WidgetKit

struct WidgetListChoice: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Shopping list"
    static let defaultQuery = WidgetListChoices()

    let id: UUID
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct WidgetListChoices: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [WidgetListChoice] {
        let lists = try? SharedShoppingStore.application().widgetLists()
        let names = Dictionary(uniqueKeysWithValues: (lists ?? []).map { ($0.id, $0.name) })
        return identifiers.compactMap { id in
            guard let name = names[id] ?? ListOwner(listID: id)?.displayName else { return nil }
            return WidgetListChoice(id: id, name: name)
        }
    }

    func suggestedEntities() async throws -> [WidgetListChoice] {
        let lists = try? SharedShoppingStore.application().widgetLists()
        return (lists ?? []).map { WidgetListChoice(id: $0.id, name: $0.name) }
    }
}

struct ChecklistConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Checklist"
    static let description = IntentDescription("Choose which shopping list appears here.")
    @Parameter(title: "List") var list: WidgetListChoice?
}

struct ListCountsConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Your lists"
    static let description = IntentDescription("Choose which lists to show, or leave blank to show enabled lists.")
    @Parameter(title: "Lists") var lists: [WidgetListChoice]?
}

struct ShoppingWidgetEntry: TimelineEntry {
    private static let logger = Logger(subsystem: "com.adrianzafir.listrunner.widgets", category: "ShoppingData")

    let date: Date
    let snapshot: WidgetShoppingSnapshot?
    var selected: WidgetListSummary? { snapshot?.lists.first { $0.id == snapshot?.checklistID } }

    @MainActor
    static func loadSnapshot(listID: UUID?, fallbackToFirst: Bool, maxRows: Int) -> WidgetShoppingSnapshot? {
        do {
            return try SharedShoppingStore.application().widgetSnapshot(
                listID: listID, fallbackToFirst: fallbackToFirst, maxRows: maxRows)
        } catch {
            let failure = error as NSError
            logger.error("Shopping snapshot unavailable: \(failure.domain, privacy: .public) code \(failure.code, privacy: .public): \(String(describing: error), privacy: .private)")
            return nil
        }
    }

    static func sample() -> Self {
        let inbox = WidgetListDescriptor(id: ListOwner.inboxListID, name: "Inbox", rgb: 0x365681)
        let woolworths = WidgetListDescriptor(id: StoreID.woolworths.listID, name: "Woolworths", rgb: 0x00723D)
        let coles = WidgetListDescriptor(id: StoreID.coles.listID, name: "Coles", rgb: 0xC02B35)
        let sampleItems = [
            ("Greek yoghurt", "1"), ("Bananas", "6"), ("Sourdough", "1"),
            ("Baby spinach", "1"), ("Whole milk", "2"), ("Cherry tomatoes", "1"),
            ("Pasta shells", "1"), ("Olive oil", "1"), ("Brown rice", "1")
        ]
        let items = sampleItems.enumerated().map { index, item in
            WidgetShoppingItem(id: UUID(uuid: (0xAA, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, UInt8(index + 1))),
                               label: item.0, quantity: item.1, statusRevision: nil)
        }
        return Self(date: .now, snapshot: WidgetShoppingSnapshot(
            lists: [WidgetListSummary(list: inbox, pending: 3), WidgetListSummary(list: woolworths, pending: 10),
                    WidgetListSummary(list: coles, pending: 4)], checklistID: woolworths.id, items: items))
    }

    var timeline: Timeline<Self> {
        Timeline(entries: [self], policy: .after(date.addingTimeInterval(snapshot == nil ? 900 : 3600)))
    }
}

struct ChecklistProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ShoppingWidgetEntry { .sample() }

    func snapshot(for configuration: ChecklistConfiguration, in context: Context) async -> ShoppingWidgetEntry {
        if context.isPreview { return .sample() }
        return await entry(for: configuration)
    }

    func timeline(for configuration: ChecklistConfiguration, in context: Context) async -> Timeline<ShoppingWidgetEntry> {
        await entry(for: configuration).timeline
    }

    @MainActor
    private func entry(for configuration: ChecklistConfiguration) -> ShoppingWidgetEntry {
        let snapshot = ShoppingWidgetEntry.loadSnapshot(
            listID: configuration.list?.id, fallbackToFirst: true, maxRows: 9)
        return ShoppingWidgetEntry(date: .now, snapshot: snapshot)
    }
}

struct ListCountsProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ShoppingWidgetEntry { .sample() }

    func snapshot(for configuration: ListCountsConfiguration, in context: Context) async -> ShoppingWidgetEntry {
        if context.isPreview { return .sample() }
        return await entry(for: configuration)
    }

    func timeline(for configuration: ListCountsConfiguration, in context: Context) async -> Timeline<ShoppingWidgetEntry> {
        await entry(for: configuration).timeline
    }

    @MainActor
    private func entry(for configuration: ListCountsConfiguration) -> ShoppingWidgetEntry {
        guard let data = ShoppingWidgetEntry.loadSnapshot(
            listID: nil, fallbackToFirst: false, maxRows: 0) else {
            return ShoppingWidgetEntry(date: .now, snapshot: nil)
        }
        var lists = data.lists
        if let chosen = configuration.lists, !chosen.isEmpty {
            let lookup = Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0) })
            var seen = Set<UUID>()
            lists = chosen.filter { seen.insert($0.id).inserted }.compactMap { lookup[$0.id] }
        }
        return ShoppingWidgetEntry(date: .now, snapshot: WidgetShoppingSnapshot(lists: lists, checklistID: nil, items: []))
    }
}

private struct WidgetTypography {
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.48, green: 0.83, blue: 0.61, alpha: 1)
            : UIColor(red: 0, green: 0.45, blue: 0.24, alpha: 1)
    })
    static let addBackground = accent.opacity(0.12)

    static var paper: Color { Color(uiColor: .systemBackground) }
}

private struct WidgetRowLayout {
    let compact: Bool
    let rowHeight: CGFloat
    let availableHeight: CGFloat

    var rowLimit: Int {
        let reserved: CGFloat = compact ? 38 : 86
        let capacity = Int(max(0, availableHeight - reserved) / (rowHeight + 1))
        return min(compact ? 2 : 9, capacity)
    }
}

private struct WidgetHeading: View {
    let title: String
    let subtitle: Text
    let compact: Bool
    let pending: Int?

    var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                subtitle
                    .textCase(.uppercase)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(WidgetTypography.accent)
                    .lineLimit(1)
                Text(title)
                    .font(compact ? .headline : .title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let pending {
                Text("\(pending) left")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WidgetTypography.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(WidgetTypography.addBackground, in: Capsule())
                    .fixedSize()
                    .invalidatableContent()
            }
        }
    }
}

private struct WidgetTickRow: View {
    let listID: UUID
    let item: WidgetShoppingItem
    let rowHeight: CGFloat
    let showsQuantity: Bool
    let accessory: Bool

    var body: some View {
        Button(intent: TickShoppingWidgetItem(listID: listID, item: item)) {
            HStack(spacing: 9) {
                Image(systemName: "circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(accessory ? Color.primary : WidgetTypography.accent)
                    .widgetAccentable()
                Text(item.label)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if showsQuantity {
                    Text(item.quantity)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Tick \(item.label)"))
        .privacySensitive()
    }
}

private struct WidgetAddLink: View {
    let listID: UUID?
    let panelCount: Int?

    var body: some View {
        Link(destination: ShoppingWidgetRoute.add(listID).url) {
            if let panelCount {
                VStack(spacing: 5) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 34))
                        .symbolRenderingMode(.monochrome)
                    Text("Add item").font(.caption.weight(.bold))
                    Text("\(panelCount) left").font(.caption2).foregroundStyle(.secondary)
                        .invalidatableContent()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 4)
                .background(WidgetTypography.addBackground, in: RoundedRectangle(cornerRadius: 15))
            } else {
                Label("Add item", systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(WidgetTypography.addBackground, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .foregroundStyle(WidgetTypography.accent)
        .widgetAccentable()
        .accessibilityLabel(Text("Add item"))
    }
}

private struct WidgetEmptyState: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

struct ChecklistWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.redactionReasons) private var redaction
    let entry: ShoppingWidgetEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryInline, .accessoryCircular, .accessoryRectangular:
                AccessoryChecklist(family: family, entry: entry, isPrivate: redaction.contains(.privacy))
            default:
                if let list = entry.selected, let data = entry.snapshot {
                    HomeChecklist(family: family, list: list, items: data.items)
                } else if entry.snapshot == nil {
                    WidgetEmptyState(title: "Lists unavailable", detail: "Open ListRunner to load your lists.")
                } else if entry.snapshot?.lists.isEmpty == true {
                    WidgetEmptyState(title: "No enabled lists", detail: "Turn on Inbox or a store in ListRunner.")
                } else {
                    WidgetEmptyState(title: "List unavailable", detail: "Edit Widget to choose a list.")
                }
            }
        }
        .widgetURL(entry.selected.map { ShoppingWidgetRoute.list($0.id).url } ?? ShoppingWidgetRoute.lists.url)
        .containerBackground(for: .widget) { WidgetTypography.paper }
    }
}

private struct HomeChecklist: View {
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 44
    let family: WidgetFamily
    let list: WidgetListSummary
    let items: [WidgetShoppingItem]

    var body: some View {
        GeometryReader { geometry in
            let isSmall = family == .systemSmall
            let isMedium = family == .systemMedium
            let compact = isSmall || isMedium
            let layout = WidgetRowLayout(compact: compact, rowHeight: rowHeight, availableHeight: geometry.size.height)
            let displayed = items.prefix(layout.rowLimit)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: compact ? 3 : 6) {
                    WidgetHeading(title: list.list.name,
                                  subtitle: isSmall ? Text("\(list.pending) pending") : Text("Next to shop"),
                                  compact: compact, pending: compact ? nil : list.pending)
                    if items.isEmpty {
                        WidgetEmptyState(title: "All caught up", detail: "No pending items")
                    } else if !displayed.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(displayed) { item in
                                Divider()
                                WidgetTickRow(listID: list.id, item: item, rowHeight: rowHeight,
                                              showsQuantity: !isSmall, accessory: false)
                            }
                        }
                        .invalidatableContent()
                    }
                    if !compact {
                        Spacer(minLength: 0)
                        HStack {
                            if list.pending > displayed.count {
                                Text("+\(list.pending - displayed.count) more in list").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            WidgetAddLink(listID: list.id, panelCount: nil)
                        }
                    }
                }
                if isMedium {
                    WidgetAddLink(listID: list.id, panelCount: list.pending)
                        .frame(width: max(68, geometry.size.width * 0.27))
                }
            }
        }
    }
}

private struct AccessoryChecklist: View {
    let family: WidgetFamily
    let entry: ShoppingWidgetEntry
    let isPrivate: Bool

    var body: some View {
        switch family {
        case .accessoryInline:
            if let list = entry.selected, !isPrivate {
                Label { Text("\(list.list.name) · \(list.pending) left") } icon: { Image(systemName: "list.bullet") }
                    .privacySensitive()
            } else {
                Label("ListRunner", systemImage: "list.bullet")
            }
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 2) {
                    Image(systemName: "list.bullet").font(.caption.weight(.semibold)).widgetAccentable()
                    if let list = entry.selected, !isPrivate {
                        Text(list.pending, format: .number)
                            .font(.headline.weight(.semibold))
                            .monospacedDigit()
                            .privacySensitive()
                            .accessibilityLabel(Text("\(list.list.name), \(list.pending) left"))
                    }
                }
            }
        default:
            if let list = entry.selected, !isPrivate {
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(list.list.name) · \(list.pending) left")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .privacySensitive()
                    if let item = entry.snapshot?.items.first {
                        WidgetTickRow(listID: list.id, item: item, rowHeight: 44,
                                      showsQuantity: false, accessory: true)
                    } else {
                        Text("All caught up").font(.headline).lineLimit(1)
                    }
                }
                .invalidatableContent()
            } else {
                Label("ListRunner", systemImage: "list.bullet")
            }
        }
    }
}

struct ListCountsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 44
    let entry: ShoppingWidgetEntry

    var body: some View {
        Group {
            if let data = entry.snapshot, !data.lists.isEmpty {
                GeometryReader { geometry in
                    let compact = family == .systemMedium
                    let layout = WidgetRowLayout(compact: compact, rowHeight: rowHeight, availableHeight: geometry.size.height)
                    let shown = data.lists.prefix(layout.rowLimit)
                    VStack(alignment: .leading, spacing: compact ? 3 : 6) {
                        WidgetHeading(title: String(localized: "Your lists"), subtitle: Text("Pending item counts"),
                                      compact: compact, pending: nil)
                        VStack(spacing: 0) {
                            ForEach(shown) { row in
                                Divider()
                                WidgetCountRow(row: row, height: rowHeight)
                            }
                        }
                        if !compact {
                            Spacer(minLength: 0)
                            HStack {
                                Text(shown.count < data.lists.count ? "View all lists" : "Open a list")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                WidgetAddLink(listID: nil, panelCount: nil)
                            }
                        }
                    }
                }
            } else if entry.snapshot == nil {
                WidgetEmptyState(title: "Lists unavailable", detail: "Open ListRunner to load your lists.")
            } else {
                WidgetEmptyState(title: "No lists to show", detail: "Choose enabled lists in Edit Widget.")
            }
        }
        .widgetURL(ShoppingWidgetRoute.lists.url)
        .containerBackground(for: .widget) { WidgetTypography.paper }
    }
}

private struct WidgetCountRow: View {
    let row: WidgetListSummary
    let height: CGFloat

    private var accent: Color {
        guard let rgb = row.list.rgb else { return .blue }
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    var body: some View {
        Link(destination: ShoppingWidgetRoute.list(row.id).url) {
            HStack(spacing: 9) {
                Capsule().fill(accent).frame(width: 4, height: 18).widgetAccentable()
                Text(row.list.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 3)
                Text(row.pending, format: .number)
                    .font(.subheadline.weight(.semibold)).monospacedDigit().invalidatableContent()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(row.list.name), \(row.pending) left"))
    }
}

struct QuickAddProvider: TimelineProvider {
    func placeholder(in context: Context) -> ShoppingWidgetEntry { ShoppingWidgetEntry(date: .now, snapshot: nil) }
    func getSnapshot(in context: Context, completion: @escaping (ShoppingWidgetEntry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ShoppingWidgetEntry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

struct QuickAddWidgetView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 40))
                .foregroundStyle(WidgetTypography.accent)
                .widgetAccentable()
            Spacer(minLength: 4)
            Text("Add item").font(.title2.weight(.bold)).lineLimit(1)
            Text("ListRunner").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetURL(ShoppingWidgetRoute.add(nil).url)
        .containerBackground(for: .widget) {
            WidgetTypography.addBackground.background(WidgetTypography.paper)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Add item in ListRunner"))
    }
}

@main
struct ListRunnerWidgetBundle: WidgetBundle {
    var body: some Widget {
        ChecklistWidget()
        YourListsWidget()
        QuickAddWidget()
        if #available(iOS 18.0, *) {
            QuickAddControl()
        }
    }
}

private struct ChecklistWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: ShoppingWidgetKind.checklist, intent: ChecklistConfiguration.self, provider: ChecklistProvider()) {
            ChecklistWidgetView(entry: $0)
        }
        .configurationDisplayName("Checklist")
        .description("See and tick pending items on a shopping list.")
        .supportedFamilies(families)
    }

    private var families: [WidgetFamily] {
        let base: [WidgetFamily] = [.systemSmall, .systemMedium, .systemLarge, .accessoryInline, .accessoryCircular, .accessoryRectangular]
        if #available(iOS 27.0, *) { return base + [.systemExtraLargePortrait] }
        return base
    }
}

private struct YourListsWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: ShoppingWidgetKind.lists, intent: ListCountsConfiguration.self, provider: ListCountsProvider()) {
            ListCountsWidgetView(entry: $0)
        }
        .configurationDisplayName("Your Lists")
        .description("See what’s left and open the list you want.")
        .supportedFamilies(families)
    }

    private var families: [WidgetFamily] {
        if #available(iOS 27.0, *) { return [.systemMedium, .systemLarge, .systemExtraLargePortrait] }
        return [.systemMedium, .systemLarge]
    }
}

private struct QuickAddWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ShoppingWidgetKind.add, provider: QuickAddProvider()) { _ in QuickAddWidgetView() }
            .configurationDisplayName("Quick Add")
            .description("Open ListRunner ready to type an item.")
            .supportedFamilies([.systemSmall])
    }
}

@available(iOS 18.0, *)
private struct QuickAddControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: ShoppingWidgetKind.addControl) {
            ControlWidgetButton(action: OpenWidgetQuickAdd(target: .addItem)) {
                Label("Add item", systemImage: "plus")
            }
        }
        .displayName("Add item")
        .description("Open ListRunner ready to type an item.")
    }
}
