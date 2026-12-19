import SwiftUI
import UniformTypeIdentifiers
import UIKit

// Share-sheet review for shared text (Paprika grocery shares, Notes, and any
// other app that shares plain text) and for single browser product pages
// (Safari and other iOS browsers). Text lines are parsed with the app's
// IngredientParser — the same parser Paprika reminder titles use — and the
// ticked raw lines are queued for the containing app to ingest; a product
// page queues one SharedBrowserProduct instead (see ShareImport.swift for
// the pure classifier). This extension never opens a retailer website,
// follows a short link, or requests Reminders access.
private struct SharePayload {
    var text: String = ""
    /// Indexes into the text's newline-separated lines that are headings
    /// (note titles / Title/Heading/Subheading-styled lines). Their items
    /// start unticked in the review sheet.
    var headingLines: Set<Int> = []
    /// URL representations (`public.url` / NSURL), in provider order.
    var urls: [String] = []
    /// Safari link-metadata title/URL when a provider vends them.
    var metadataTitle: String?
    var metadataURL: String?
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
            combined.urls.append(contentsOf: payload.urls)
            if combined.metadataTitle == nil { combined.metadataTitle = payload.metadataTitle }
            if combined.metadataURL == nil { combined.metadataURL = payload.metadataURL }
            if !combined.text.isEmpty {
                combined.text += "\n"
                let offset = combined.text.components(separatedBy: .newlines).count
                combined.headingLines.formUnion(payload.headingLines.map { $0 + offset })
                combined.text += payload.text
            } else {
                combined.text = payload.text
                combined.headingLines = payload.headingLines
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
        var result = SharePayload()
        // URL and Safari link-metadata representations are gathered
        // alongside (never instead of) the text representations below:
        // browsers vend title and URL as separate representations of one
        // provider, and either alone is only half a product share.
        if provider.canLoadObject(ofClass: NSURL.self),
           let url: NSURL = await loadItem(NSURL.self, from: provider) {
            result.urls.append((url as URL).absoluteString)
        } else if provider.registeredTypeIdentifiers.contains("public.url"),
                  let data = await loadData("public.url", from: provider),
                  let string = String(data: data, encoding: .utf8)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !string.isEmpty {
            result.urls.append(string)
        }
        // Safari link metadata (LPLinkMetadata) is not loaded here: in
        // the iOS 27 SDK it no longer conforms to NSItemProviderReading
        // for Swift `loadObject`, and Safari already vends the page
        // title and URL as ordinary representations, which the
        // classifier above handles. The payload's metadata fields stay
        // nil on this host; the pure classifier still accepts metadata
        // inputs should a future host provide them.
        if let text = await textPayload(from: provider) {
            result.text = text.text
            result.headingLines = text.headingLines
        }
        if result.text.isEmpty, result.urls.isEmpty,
           result.metadataTitle == nil, result.metadataURL == nil {
            return nil
        }
        return result
    }

    // The text representations, in their established priority order (see
    // the representation-order note on `payload(from:)`). A URL-only
    // provider no longer falls through to "URL string as text" here —
    // the URL reaches the classifier through `urls` instead.
    private func textPayload(from provider: NSItemProvider) async -> SharePayload? {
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
    /// Non-nil when the share classified as one browser product page;
    /// the review then edits this product instead of text lines.
    @State private var browserCandidate: ShareBrowserProductCandidate?
    @State private var matchedKnownStore: ShareKnownStore?
    @State private var productName: String = ""
    @State private var productQuantity: Int = 1
    @State private var destinationID: UUID?
    @State private var loaded = false
    @State private var confirmedName: String?
    @State private var confirmedDestination: ShareImportDestination?
    @State private var openFailed = false

    private var destinations: [ShareImportDestination] { snapshot?.destinations ?? [] }
    private var selectedDestination: ShareImportDestination? {
        destinations.first { $0.id == destinationID } ?? destinations.first
    }

    // Browser-product destinations: the snapshot destinations plus, when
    // the page's store has no enabled destination, an explicit Inbox
    // entry (even while Inbox is off) so the exact link always has a
    // usable home. Plain-text shares never see the extra entry.
    private var productDestinations: [ShareImportDestination] {
        guard browserCandidate != nil else { return destinations }
        let matchedID = ShareBrowserProductParser.destination(
            for: matchedKnownStore, in: destinations)?.id
        return ShareBrowserProductParser.effectiveDestinations(
            destinations, inboxListID: snapshot?.inboxListID, matchedDestinationID: matchedID)
    }

    private var selectedProductDestination: ShareImportDestination? {
        productDestinations.first { $0.id == destinationID } ?? productDestinations.first
    }

    private func isOffInboxDestination(_ destination: ShareImportDestination) -> Bool {
        destination.id == snapshot?.inboxListID
            && !destinations.contains(where: { $0.id == destination.id })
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
                        if confirmedDestination == nil, browserCandidate != nil {
                            // Saved to an off Inbox. It is findable right
                            // away in All items under Inbox; turning Inbox
                            // on (its own list scope) stays the person's
                            // explicit choice in ListRunner.
                            Text("Find it in All items under Inbox.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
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
                } else if browserCandidate != nil {
                    if productDestinations.isEmpty {
                        message("Open ListRunner and choose a store first.")
                    } else {
                        productReview
                    }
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
                    if loaded, confirmedName == nil,
                       !destinations.isEmpty || !productDestinations.isEmpty,
                       browserCandidate != nil || !items.isEmpty {
                        ToolbarItem(placement: .confirmationAction) {
                            if browserCandidate != nil {
                                Button("Add Item") { addProduct() }
                                    .disabled(productNameIsEmpty || selectedProductDestination == nil)
                                    .accessibilityIdentifier("share-add-product")
                            } else {
                                Button(addTitle) { add() }
                                    .disabled(ticked.isEmpty || selectedDestination == nil)
                                    .accessibilityIdentifier("share-add-items")
                            }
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

    private var productNameIsEmpty: Bool {
        productName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var productReview: some View {
        List {
            Section {
                TextField("Name", text: $productName)
                    .accessibilityIdentifier("share-product-name")
                Stepper(value: $productQuantity, in: 1...99) {
                    Text("Quantity \(productQuantity)")
                }
                .accessibilityIdentifier("share-product-quantity")
                if let candidate = browserCandidate,
                   let host = ShareBrowserProductParser.host(ofSanitizedURL: candidate.urlString) {
                    Text(host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Product")
            } footer: {
                Text(productNote)
            }
            Section {
                Picker("Add to", selection: Binding(
                    get: { selectedProductDestination?.id ?? productDestinations[0].id },
                    set: { destinationID = $0 })) {
                    ForEach(productDestinations) { destination in
                        Text(destination.name).tag(destination.id)
                    }
                }
                .accessibilityIdentifier("share-product-destination-picker")
            }
        }
    }

    /// Honest copy for the three matching cases: the page's store is
    /// enabled and chosen, its store is enabled but another list was
    /// picked, its store is registered but off, or the site is unknown.
    private var productNote: String {
        if let selected = selectedProductDestination, isOffInboxDestination(selected) {
            let intro = matchedKnownStore.map { "\($0.displayName) is off in ListRunner." }
                ?? "This site isn't a registered store in ListRunner yet."
            return intro + " It will save to Inbox with this link kept — find it in All items under Inbox, or turn Inbox on in ListRunner to see it as its own list."
        }
        guard let known = matchedKnownStore else {
            return "This site isn't a registered store in ListRunner yet. Adding it keeps a plain item with this link — opening it uses your browser."
        }
        guard destinations.contains(where: { $0.storeID == known.storeID }) else {
            return "\(known.displayName) is off in ListRunner. Adding it here keeps a plain item with this link — turn \(known.displayName) on in ListRunner to shop it as a \(known.displayName) product."
        }
        if selectedProductDestination?.storeID == known.storeID {
            return "This is a \(known.displayName) product page. It will stay on the \(known.displayName) list and reopen this exact page."
        }
        return "This is a \(known.displayName) product page. Adding it to \(selectedProductDestination?.name ?? "another list") keeps the link, but it won't be tied to \(known.displayName) shopping."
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
        let input = ShareBrowserProductInput(text: payload.text, urls: payload.urls,
                                             metadataTitle: payload.metadataTitle,
                                             metadataURL: payload.metadataURL)
        if let candidate = ShareBrowserProductParser.candidate(from: input) {
            browserCandidate = candidate
            let host = ShareBrowserProductParser.host(ofSanitizedURL: candidate.urlString) ?? ""
            let known = ShareBrowserProductParser.knownStore(
                forSanitizedURL: candidate.urlString, in: snapshot?.knownStores ?? [])
            matchedKnownStore = known
            productName = ShareBrowserProductParser.cleanedTitle(
                    candidate.title, host: host, matchedStoreName: known?.displayName)
                ?? ShareBrowserProductParser.editableNameFallback(forSanitizedURL: candidate.urlString)
                ?? ""
            let last = groupDefaults?.string(forKey: "shareImportLastDestination.v1")
                .flatMap(UUID.init(uuidString:))
            let matchedDestinationID = ShareBrowserProductParser.destination(
                for: known, in: destinations)?.id
            destinationID = matchedDestinationID
                ?? (ShareBrowserProductParser.prefersInboxFallback(
                        forSanitizedURL: candidate.urlString,
                        matchedDestinationID: nil) ? snapshot?.inboxListID : nil)
                ?? ShareImportDestinationChoice.selectedID(
                    destinations: destinations, lastShareListID: last,
                    snapshotPreferredListID: snapshot?.preferredListID)
            loaded = true
            return
        }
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

    private func addProduct() {
        guard let candidate = browserCandidate, let destination = selectedProductDestination,
              let sanitized = ShareBrowserProductParser.sanitizeURL(candidate.urlString)
        else { return }
        let name = productName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 512 else { return }
        let product = SharedBrowserProduct(name: name, url: sanitized,
                                           sourceStoreID: matchedKnownStore?.storeID,
                                           quantity: productQuantity)
        let request = ShareImportRequest(id: UUID(), createdAt: Date(),
                                         destinationListID: destination.id, lines: [name],
                                         browserProduct: product)
        guard enqueue(request) else { return }
        groupDefaults?.set(destination.id.uuidString, forKey: "shareImportLastDestination.v1")
        confirmedName = destination.name
        if isOffInboxDestination(destination) {
            // No list to open: Inbox stays off until the person turns
            // it on in ListRunner (see the confirmation hint).
            confirmedDestination = nil
            UIAccessibility.post(notification: .announcement,
                                 argument: "Added to Inbox. Find it in All items under Inbox.")
        } else {
            confirmedDestination = destination
            UIAccessibility.post(notification: .announcement,
                                 argument: "Added to \(destination.name). Tap Open ListRunner to see it.")
        }
    }
}
