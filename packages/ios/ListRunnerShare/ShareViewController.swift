import SwiftUI
import UniformTypeIdentifiers
import UIKit

// Share-sheet review for shared text (Paprika grocery shares, Notes, and any
// other app that shares plain text). Lines are parsed with the app's
// IngredientParser — the same parser Paprika reminder titles use — and the
// ticked raw lines are queued for the containing app to ingest. This
// extension never opens a retailer website or requests Reminders access.
private struct SharePayload {
    var text: String = ""
    /// Indexes into the text's newline-separated lines that are headings
    /// (note titles / Title/Heading/Subheading-styled lines). Their items
    /// start unticked in the review sheet.
    var headingLines: Set<Int> = []
}

final class ShareViewController: UIViewController {
    private var hostingController: UIHostingController<ShareReviewRoot>?

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = ShareReviewRoot(
            loadPayload: { [weak self] in await self?.sharedPayload() ?? SharePayload() },
            snapshot: ShareImportSnapshotLoader.load(),
            groupDefaults: UserDefaults(suiteName: "group.com.adrianzafir.listrunner"),
            enqueue: { request in
                guard let directory = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: "group.com.adrianzafir.listrunner") else { return false }
                do {
                    try ShareImportQueue(directory: directory
                        .appendingPathComponent("ListRunner/ShareQueue", isDirectory: true))
                        .enqueue(request)
                    return true
                } catch { return false }
            },
            parser: .application,
            openDestination: { [weak self] destination in
                guard let self else { return false }
                return ShareAppOpening.openListRunner(destinationListID: destination.id, from: self)
            },
            finish: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            },
            cancel: { [weak self] in
                self?.extensionContext?.cancelRequest(withError: NSError(
                    domain: "com.adrianzafir.listrunner.share", code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "Cancelled"]))
            })
        let hosting = UIHostingController(rootView: root)
        hostingController = hosting
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hosting.didMove(toParent: self)
        preferredContentSize = CGSize(width: 390, height: 520)
    }

    private func sharedPayload() async -> SharePayload {
        let providers = (extensionContext?.inputItems ?? [])
            .compactMap { $0 as? NSExtensionItem }
            .flatMap { $0.attachments ?? [] }
        var combined = SharePayload()
        for provider in providers {
            guard let payload = await payload(from: provider) else { continue }
            if !combined.text.isEmpty {
                combined.text += "\n"
                let offset = combined.text.components(separatedBy: .newlines).count
                combined.headingLines.formUnion(payload.headingLines.map { $0 + offset })
                combined.text += payload.text
            } else {
                combined = payload
            }
        }
        return combined
    }

    // Representation order matters: some apps (Paprika) vend shared text as
    // an NSKeyedArchiver binary plist rather than plain text, and a coerced
    // NSString load can return those bytes decoded as if they were text.
    // Every candidate is readability-gated, archived data is unarchived by
    // ShareTextDecoding, and unreadable payloads yield no text at all.
    // Attributed payloads also contribute heading lines (below); plain
    // payloads use the first-line-title fallback in ShareTextDecoding.
    private func payload(from provider: NSItemProvider) async -> SharePayload? {
        if provider.canLoadObject(ofClass: NSString.self),
           let string: NSString = await loadItem(NSString.self, from: provider),
           let readable = ShareTextDecoding.readableText(string as String) {
            return SharePayload(text: readable,
                                headingLines: ShareTextDecoding.plainTextHeadingLines(in: readable))
        }
        if provider.canLoadObject(ofClass: NSAttributedString.self),
           let attributed: NSAttributedString = await loadItem(NSAttributedString.self, from: provider),
           let readable = ShareTextDecoding.readableText(attributed.string) {
            return SharePayload(text: readable, headingLines: headingLines(in: attributed))
        }
        for identifier in dataIdentifiers(in: provider) {
            guard let data = await loadData(identifier, from: provider) else { continue }
            if let attributed = ShareTextDecoding.attributedString(from: data),
               let readable = ShareTextDecoding.readableText(attributed.string) {
                return SharePayload(text: readable, headingLines: headingLines(in: attributed))
            }
            if let decoded = ShareTextDecoding.text(from: data) {
                return SharePayload(text: decoded,
                                    headingLines: ShareTextDecoding.plainTextHeadingLines(in: decoded))
            }
        }
        // Last resorts for providers that vend objects without advertising
        // them through canLoadObject; still readability-gated.
        if let string: NSString = await loadItem(NSString.self, from: provider),
           let readable = ShareTextDecoding.readableText(string as String) {
            return SharePayload(text: readable,
                                headingLines: ShareTextDecoding.plainTextHeadingLines(in: readable))
        }
        if let attributed: NSAttributedString = await loadItem(NSAttributedString.self, from: provider),
           let readable = ShareTextDecoding.readableText(attributed.string) {
            return SharePayload(text: readable, headingLines: headingLines(in: attributed))
        }
        if provider.canLoadObject(ofClass: NSURL.self),
           let url: NSURL = await loadItem(NSURL.self, from: provider),
           let readable = ShareTextDecoding.readableText((url as URL).absoluteString) {
            return SharePayload(text: readable,
                                headingLines: ShareTextDecoding.plainTextHeadingLines(in: readable))
        }
        return nil
    }

    /// Title/Heading/Subheading-styled lines from a note's formatting:
    /// per-paragraph font size/weight and paragraph spacing, classified by
    /// the pure detector in ShareTextDecoding. Falls back to the plain-text
    /// title rule when no styled heading is found.
    private func headingLines(in attributed: NSAttributedString) -> Set<Int> {
        let lines = attributed.string.components(separatedBy: .newlines)
        var styles: [ShareTextDecoding.ParagraphStyle] = []
        var characterOffset = 0
        for (index, line) in lines.enumerated() {
            if line.isEmpty {
                styles.append(ShareTextDecoding.ParagraphStyle())
            } else {
                let attributes = attributed.attributes(at: characterOffset, effectiveRange: nil)
                let font = attributes[.font] as? UIFont
                let traits = font?.fontDescriptor.object(forKey: .traits)
                    as? [UIFontDescriptor.TraitKey: Any]
                let weight = (traits?[.weight] as? NSNumber)?.doubleValue ?? 0
                let bold = font?.fontDescriptor.symbolicTraits.contains(.traitBold) == true
                    || weight >= UIFont.Weight.semibold.rawValue
                let spacing = (attributes[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacingBefore ?? 0
                // Apps that share formatted text (for example an
                // OurGroceries list sent by email) can show crossed-off
                // items with strikethrough instead of a checkbox marker.
                let struckThrough = (attributes[.strikethroughStyle] as? NSNumber)?.intValue ?? 0
                styles.append(ShareTextDecoding.ParagraphStyle(
                    fontSize: font.map { Double($0.pointSize) }, isBold: bold, spacingBefore: spacing,
                    isStruckThrough: struckThrough != 0))
            }
            characterOffset += line.utf16.count
            if index < lines.count - 1 { characterOffset += 1 }
        }
        let detected = ShareTextDecoding.headingLines(lines: lines, styles: styles)
        return detected.isEmpty
            ? ShareTextDecoding.plainTextHeadingLines(in: attributed.string)
            : detected
    }

    private func dataIdentifiers(in provider: NSItemProvider) -> [String] {
        let registered = provider.registeredTypeIdentifiers
        let preferred = ["public.utf8-plain-text", "public.plain-text", "public.utf16-plain-text",
                         "public.rtf", "public.html", "public.data",
                         "com.apple.property-list", "public.property-list"]
        var ordered = preferred.filter { registered.contains($0) }
        // Then any other registered data representation (for example a
        // custom archived-data type), in the provider's own order.
        for identifier in registered where !ordered.contains(identifier) {
            if UTType(identifier)?.conforms(to: .data) == true {
                ordered.append(identifier)
            }
        }
        return ordered
    }

    private func loadItem<T: NSItemProviderReading>(_ type: T.Type, from provider: NSItemProvider) async -> T? {
        await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: type) { value, _ in
                continuation.resume(returning: value as? T)
            }
        }
    }

    private func loadData(_ identifier: String, from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}

private enum ShareImportSnapshotLoader {
    static func load() -> ShareImportSnapshot? {
        guard let directory = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.adrianzafir.listrunner") else { return nil }
        let url = directory.appendingPathComponent("ListRunner/ShareDestinations.json")
        return try? JSONDecoder().decode(ShareImportSnapshot.self, from: Data(contentsOf: url))
    }
}

private struct ShareReviewRoot: View {
    let loadPayload: () async -> SharePayload
    let snapshot: ShareImportSnapshot?
    let groupDefaults: UserDefaults?
    let enqueue: (ShareImportRequest) -> Bool
    let parser: IngredientParser
    let openDestination: (ShareImportDestination) -> Bool
    let finish: () -> Void
    let cancel: () -> Void

    @State private var items: [ShareTextItem] = []
    @State private var ticked: Set<Int> = []
    @State private var destinationID: UUID?
    @State private var loaded = false
    @State private var confirmedName: String?
    @State private var confirmedDestination: ShareImportDestination?
    @State private var openFailed = false

    private var destinations: [ShareImportDestination] { snapshot?.destinations ?? [] }
    private var selectedDestination: ShareImportDestination? {
        destinations.first { $0.id == destinationID } ?? destinations.first
    }

    var body: some View {
        NavigationStack {
            Group {
                if let confirmedName {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.green)
                        Text(openFailed
                             ? "Added to \(confirmedName). Open ListRunner to see them."
                             : "Added to \(confirmedName).")
                            .multilineTextAlignment(.center)
                        if let confirmedDestination, !openFailed {
                            Button {
                                // The share file was atomically queued in
                                // add() before this button appeared, so
                                // the app can ingest before showing the
                                // list. If opening fails, keep the plain
                                // "Open ListRunner to see them." message.
                                if !openDestination(confirmedDestination) {
                                    openFailed = true
                                    UIAccessibility.post(notification: .announcement, argument:
                                        "Added to \(confirmedDestination.name). Open ListRunner to see them.")
                                }
                            } label: {
                                Label("Open ListRunner", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("share-open-listrunner")
                        }
                        Button("Done", action: finish)
                            .accessibilityIdentifier("share-done")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                    .accessibilityIdentifier("share-import-confirmed")
                } else if !loaded {
                    ProgressView("Reading shared text…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if destinations.isEmpty {
                    message("Open ListRunner and choose a store first.")
                } else if items.isEmpty {
                    message("No items found in the shared text.")
                } else {
                    review
                }
            }
            .navigationTitle("Add to ListRunner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if confirmedName == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: cancel)
                            .accessibilityIdentifier("share-cancel")
                    }
                    if loaded, confirmedName == nil, !destinations.isEmpty, !items.isEmpty {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(addTitle) { add() }
                                .disabled(ticked.isEmpty || selectedDestination == nil)
                                .accessibilityIdentifier("share-add-items")
                        }
                    }
                }
            }
        }
        .task { await load() }
    }

    private var review: some View {
        List {
            Section {
                Picker("Add to", selection: Binding(
                    get: { selectedDestination?.id ?? destinations[0].id },
                    set: { destinationID = $0 })) {
                    ForEach(destinations) { destination in
                        Text(destination.name).tag(destination.id)
                    }
                }
                .accessibilityIdentifier("share-destination-picker")
            }
            Section {
                ForEach(items.indices, id: \.self) { index in
                    Toggle(isOn: Binding(
                        get: { ticked.contains(index) },
                        set: { on in ticked.formUnion(on ? [index] : []) ; if !on { ticked.remove(index) } })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(items[index].name)
                            if items[index].amount != nil || items[index].unit != nil {
                                Text(items[index].quantityText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("share-item-toggle-\(index)")
                }
            } footer: {
                Text("Sharing the same items again adds them to the matching items already on the list.")
            }
        }
    }

    private func message(_ text: String) -> some View {
        VStack(spacing: 16) {
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Close", action: cancel)
                .accessibilityIdentifier("share-close")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var addTitle: String {
        let count = ticked.reduce(0) { $0 + items[$1].rawLines.count }
        return count == 1 ? "Add 1 Item" : "Add \(count) Items"
    }

    private func load() async {
        let payload = await loadPayload()
        items = ShareTextParser.items(in: payload.text, parser: parser,
                                      headingLines: payload.headingLines)
        ticked = Set(items.indices.filter { items[$0].startsTicked })
        let last = groupDefaults?.string(forKey: "shareImportLastDestination.v1")
            .flatMap(UUID.init(uuidString:))
        destinationID = ShareImportDestinationChoice.selectedID(
            destinations: destinations, lastShareListID: last,
            snapshotPreferredListID: snapshot?.preferredListID)
        loaded = true
    }

    private func add() {
        guard let destination = selectedDestination else { return }
        let lines = ticked.sorted().flatMap { items[$0].rawLines }
        guard !lines.isEmpty else { return }
        let request = ShareImportRequest(id: UUID(), createdAt: Date(),
                                         destinationListID: destination.id, lines: lines)
        guard enqueue(request) else { return }
        groupDefaults?.set(destination.id.uuidString, forKey: "shareImportLastDestination.v1")
        confirmedName = destination.name
        confirmedDestination = destination
        UIAccessibility.post(notification: .announcement,
                             argument: "Added to \(destination.name). Tap Open ListRunner to see them.")
        // Stay open until the person taps Open ListRunner (the intent
        // foregrounds the app on that list) or Done.
    }
}
