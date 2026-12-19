import Foundation

// Shared-text import for the share extension and the containing app.
// This file is compiled into both targets: it must stay Foundation-only and
// free of SwiftData, EventKit and store-registry types. Ingredient parsing
// itself is never reimplemented here; lines go through IngredientParser,
// exactly as Paprika reminder titles do in PaprikaImportPlanner.

struct ShareImportDestination: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let rgb: UInt32?
    /// Raw registry store id (`StoreID.rawValue`) for store destinations,
    /// nil for Inbox. Kept as a plain string: this file must stay free of
    /// store-registry types so the share extension can compile it.
    var storeID: String? = nil

    init(id: UUID, name: String, rgb: UInt32?, storeID: String? = nil) {
        self.id = id; self.name = name; self.rgb = rgb; self.storeID = storeID
    }
}

/// One registered store the containing app knows about, published so the
/// share extension can tell "a Coles page, but Coles is off" apart from
/// "a site ListRunner has never heard of" without registry code of its
/// own. `hosts` are the store's allowed hosts, lowercased.
struct ShareKnownStore: Codable, Equatable, Sendable {
    let storeID: String
    let displayName: String
    let hosts: [String]
}

struct ShareImportSnapshot: Codable, Equatable, Sendable {
    let destinations: [ShareImportDestination]
    let preferredListID: UUID?
    /// Every registered store, enabled or not. Optional so a snapshot
    /// written by an older build (destinations only) still decodes.
    var knownStores: [ShareKnownStore]? = nil
    /// The permanent Inbox list id, published even while Inbox is off so
    /// a browser product whose store is unavailable can be saved there
    /// explicitly (see effectiveDestinations). Optional for the same
    /// backward-compatibility reason as knownStores.
    var inboxListID: UUID? = nil

    init(destinations: [ShareImportDestination], preferredListID: UUID?,
         knownStores: [ShareKnownStore]? = nil, inboxListID: UUID? = nil) {
        self.destinations = destinations; self.preferredListID = preferredListID
        self.knownStores = knownStores; self.inboxListID = inboxListID
    }
}

/// Destination preference, following plan.md: the last share destination,
/// else the last-used Add destination (the snapshot's preferred list), else
/// the first available entry. Pure UUID logic so both targets share it.
enum ShareImportDestinationChoice {
    static func preferredID(lastAddListID: UUID?, availableListIDs: [UUID]) -> UUID? {
        if let lastAddListID, availableListIDs.contains(lastAddListID) { return lastAddListID }
        return availableListIDs.first
    }

    /// Whether a queued request may ingest into its destination now.
    /// Destinations must be currently available, with one explicit
    /// exception: a browser product the person reviewed against an
    /// off Inbox saves into Inbox (link kept, no store enabled) instead
    /// of waiting as unavailable. Plain-text shares keep the old rule.
    static func allowsIngestion(destinationListID: UUID, availableListIDs: [UUID],
                                inboxListID: UUID?, isBrowserProduct: Bool) -> Bool {
        if availableListIDs.contains(destinationListID) { return true }
        return isBrowserProduct && destinationListID == inboxListID
    }

    static func selectedID(destinations: [ShareImportDestination],
                           lastShareListID: UUID?, snapshotPreferredListID: UUID?) -> UUID? {
        if let lastShareListID, destinations.contains(where: { $0.id == lastShareListID }) {
            return lastShareListID
        }
        if let snapshotPreferredListID,
           destinations.contains(where: { $0.id == snapshotPreferredListID }) {
            return snapshotPreferredListID
        }
        return destinations.first?.id
    }
}

/// Decoding shared payloads into text. Some apps (Paprika) vend their shared
/// text only as archived data: an NSKeyedArchiver binary plist whose root
/// object is an NSString/NSAttributedString. Interpreting those bytes as
/// UTF-8 shows the plist innards as fake list lines, so archived payloads
/// are unarchived first and anything still unreadable is dropped entirely.
enum ShareTextDecoding {
    /// Nil for empty text, binary-plist bytes shown as text, and text with
    /// control characters or replacement characters a lossy decode leaves.
    static func readableText(_ candidate: String) -> String? {
        guard !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !candidate.hasPrefix("bplist00") else { return nil }
        for scalar in candidate.unicodeScalars {
            if scalar.value == 0xFFFD { return nil }
            if scalar.value < 32, scalar.value != 9, scalar.value != 10, scalar.value != 13 { return nil }
            if (127...159).contains(scalar.value) { return nil }
        }
        return candidate
    }

    static func text(from data: Data) -> String? {
        if let archived = text(fromKeyedArchive: data), let readable = readableText(archived) {
            return readable
        }
        for encoding in [String.Encoding.utf8, .utf16] {
            if let decoded = String(data: data, encoding: encoding),
               let readable = readableText(decoded) {
                return readable
            }
        }
        return nil
    }

    /// The attributed string inside an archived payload, when the root (or a
    /// preferred dictionary value) actually is one. Lets callers inspect
    /// formatting instead of flattening to a plain string first.
    static func attributedString(from data: Data) -> NSAttributedString? {
        guard let root = archivedRoot(from: data) else { return nil }
        if let attributed = root as? NSAttributedString { return attributed }
        if let dictionary = root as? NSDictionary {
            for key in ["root", "string", "text", "value"] {
                if let attributed = dictionary[key] as? NSAttributedString { return attributed }
            }
        }
        return nil
    }

    private static func text(fromKeyedArchive data: Data) -> String? {
        guard let root = archivedRoot(from: data) else { return nil }
        if let string = root as? NSString { return string as String }
        if let attributed = root as? NSAttributedString { return attributed.string }
        if let array = root as? NSArray {
            let strings = array.compactMap { $0 as? NSString }.map { $0 as String }
            if !strings.isEmpty { return strings.joined(separator: "\n") }
            return nil
        }
        if let dictionary = root as? NSDictionary {
            for key in ["root", "string", "text", "value"] {
                if let string = dictionary[key] as? NSString { return string as String }
                if let attributed = dictionary[key] as? NSAttributedString { return attributed.string }
            }
            let strings = dictionary.allValues.compactMap { $0 as? NSString }
            if strings.count == 1, let only = strings.first { return only as String }
        }
        return nil
    }

    private static func archivedRoot(from data: Data) -> Any? {
        let isBinaryPlist = data.count >= 8 && data.prefix(8).elementsEqual("bplist00".utf8)
        let isXMLPlist = data.count >= 5 && data.prefix(5).elementsEqual("<?xml".utf8)
        guard isBinaryPlist || isXMLPlist,
              let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = false
        defer { unarchiver.finishDecoding() }
        if let string = unarchiver.decodeObject(of: NSString.self, forKey: "root") { return string }
        if let attributed = unarchiver.decodeObject(of: NSAttributedString.self, forKey: "root") { return attributed }
        if let array = unarchiver.decodeObject(of: NSArray.self, forKey: "root") { return array }
        if let dictionary = unarchiver.decodeObject(of: NSDictionary.self, forKey: "root") { return dictionary }
        return nil
    }

    struct ParagraphStyle: Equatable, Sendable {
        var fontSize: Double?
        var isBold: Bool
        var spacingBefore: Double
        /// Strikethrough formatting: an app sharing an already-crossed-off
        /// item as formatted text (for example OurGroceries lists sent by
        /// email). Such lines start unticked, like headings.
        var isStruckThrough: Bool

        init(fontSize: Double? = nil, isBold: Bool = false, spacingBefore: Double = 0,
             isStruckThrough: Bool = false) {
            self.fontSize = fontSize
            self.isBold = isBold
            self.spacingBefore = spacingBefore
            self.isStruckThrough = isStruckThrough
        }
    }

    /// Heading-styled lines (Title/Heading/Subheading) from paragraph
    /// formatting: clearly larger than the body size (the smallest font in
    /// the text), large in absolute terms, or larger and bold/spaced. A
    /// bold line at body size stays ordinary text. Strikethrough lines are
    /// included too: they are already crossed off in the source app.
    static func headingLines(lines: [String], styles: [ParagraphStyle]) -> Set<Int> {
        guard lines.count == styles.count else { return [] }
        let nonblank = lines.indices.filter {
            !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty
        }
        let bodySize = nonblank.compactMap { styles[$0].fontSize }.min() ?? 12
        var headings: Set<Int> = []
        for index in nonblank {
            let style = styles[index]
            let size = style.fontSize ?? bodySize
            let heading = style.isStruckThrough
                || size >= 20
                || (size > bodySize && size >= bodySize * 1.3)
                || (size > bodySize && (style.isBold || style.spacingBefore >= 8))
                || (style.isBold && size >= bodySize * 1.15)
            if heading { headings.insert(index) }
        }
        return headings
    }

    /// Plain-text fallback for a note's title line: the first line (itself
    /// not a list line) when it is followed by a blank line or by list
    /// lines, with more items after it. A single-line share such as
    /// Paprika's archived "challah" never qualifies, and neither does an
    /// ordinary first item followed by ordinary items.
    static func plainTextHeadingLines(in text: String) -> Set<Int> {
        let lines = text.components(separatedBy: .newlines)
        guard lines.count >= 2,
              !lines[0].trimmingCharacters(in: .whitespaces).isEmpty,
              !isListLine(lines[0]),
              lines.dropFirst().contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else { return [] }
        let second = lines[1]
        if second.trimmingCharacters(in: .whitespaces).isEmpty || isListLine(second) {
            return [0]
        }
        return []
    }

    private static func isListLine(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return ShareTextParser.cleanedLine(trimmed) != trimmed
    }
}

/// One browser-shared product page, as queued by the share extension.
/// `url` is already sanitized by `ShareBrowserProductParser` (https only,
/// no credentials, tracking parameters dropped, variant parameters kept).
/// `sourceStoreID` is the registered store whose hosts matched the URL,
/// when one did — whether that store is currently enabled or not. The
/// containing app re-validates all of this at ingestion; the extension
/// copy is only a suggestion. `lines` on the enclosing request carries
/// the reviewed name as a plain-text fallback, so an older build that
/// cannot read `browserProduct` still adds the named item.
struct SharedBrowserProduct: Codable, Equatable, Sendable {
    var name: String
    var url: String
    var sourceStoreID: String?
    var quantity: Int?

    init(name: String, url: String, sourceStoreID: String? = nil, quantity: Int? = nil) {
        self.name = name; self.url = url; self.sourceStoreID = sourceStoreID
        self.quantity = quantity
    }
}

struct ShareImportRequest: Codable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let destinationListID: UUID
    let lines: [String]
    /// Nil for plain-text shares (every request written before browser
    /// products existed decodes as nil) and for text fallback.
    var browserProduct: SharedBrowserProduct? = nil

    init(id: UUID, createdAt: Date, destinationListID: UUID, lines: [String],
         browserProduct: SharedBrowserProduct? = nil) {
        self.id = id; self.createdAt = createdAt
        self.destinationListID = destinationListID; self.lines = lines
        self.browserProduct = browserProduct
    }
}

/// Everything the extension could learn about one share without opening
/// anything: text representations, URL representations, and Safari's
/// link metadata when a provider vends it. No networking ever happens
/// here — a short link stays a short link until the person opens it.
struct ShareBrowserProductInput: Equatable, Sendable {
    var text: String = ""
    var urls: [String] = []
    var metadataTitle: String?
    var metadataURL: String?
}

/// One sanitized product URL plus the raw page title that came with it
/// (cleaned, but before any store-name suffix stripping).
struct ShareBrowserProductCandidate: Equatable, Sendable {
    var title: String?
    var urlString: String
}

/// Pure classification and URL handling for browser shares. A share is a
/// browser product only when it resolves to exactly one sanitized URL
/// and no list text beyond an optional title line — anything else keeps
/// the plain-text Paprika/Notes/OurGroceries behaviour untouched.
enum ShareBrowserProductParser {
    static func candidate(from input: ShareBrowserProductInput) -> ShareBrowserProductCandidate? {
        var rawURLs = input.urls
        if let metadataURL = input.metadataURL { rawURLs.append(metadataURL) }
        var titleLines: [String] = []
        for rawLine in input.text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if sanitizeURL(line) != nil {
                rawURLs.append(line)
                continue
            }
            // A title and its URL on one line ("Title https://…"), as
            // some browsers share them. Only the final token is tried.
            if let split = line.lastIndex(where: { $0 == " " || $0 == "\t" }),
               sanitizeURL(String(line[line.index(after: split)...])) != nil {
                rawURLs.append(String(line[line.index(after: split)...]))
                titleLines.append(String(line[..<split]))
                continue
            }
            titleLines.append(line)
        }
        var distinct: [String] = []
        for raw in rawURLs {
            guard let sanitized = sanitizeURL(raw), !distinct.contains(sanitized) else { continue }
            distinct.append(sanitized)
        }
        guard distinct.count == 1, let urlString = distinct.first else { return nil }
        // More than one non-URL text line means this is a list or a note
        // that happens to contain a link, not a single product page.
        guard titleLines.count <= 1 else { return nil }
        let host = host(ofSanitizedURL: urlString)
        let title = cleanedTitle(input.metadataTitle, host: host, matchedStoreName: nil)
            ?? cleanedTitle(titleLines.first, host: host, matchedStoreName: nil)
        return ShareBrowserProductCandidate(title: title, urlString: urlString)
    }

    /// The https URL to keep, or nil when `raw` is not a safe product
    /// link. Rules: http is upgraded to https; credentials, non-443
    /// ports, whitespace/control characters and paths that are only "/"
    /// are rejected; known tracking/session query parameters and Amazon
    /// `ref=` path segments are dropped; every other query parameter
    /// (size/colour/variant selections) is kept verbatim and in order;
    /// a fragment is kept only when it is a SPA-style "/route".
    /// Idempotent: sanitizing a sanitized URL returns it unchanged.
    static func sanitizeURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0xFFFD || scalar.value < 32 || (127...159).contains(scalar.value) {
                return nil
            }
        }
        guard !trimmed.contains(where: { $0 == " " || $0 == "\t" }) else { return nil }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        var path = components.percentEncodedPath
        guard !path.isEmpty, path != "/" else { return nil }
        // Amazon appends "/ref=…" (and similar) after the product path;
        // it identifies the search session, not the product.
        path = path.split(separator: "/", omittingEmptySubsequences: false)
            .filter { !$0.lowercased().hasPrefix("ref=") }
            .joined(separator: "/")
        guard !path.isEmpty, path != "/" else { return nil }
        var keptQuery: [String] = []
        if let query = components.percentEncodedQuery, !query.isEmpty {
            for item in query.split(separator: "&", omittingEmptySubsequences: false) {
                guard !item.isEmpty else { continue }
                let namePart = item.split(separator: "=", maxSplits: 1).first.map(String.init) ?? String(item)
                let name = (namePart.removingPercentEncoding ?? namePart).lowercased()
                if isTrackingParameter(name) { continue }
                keptQuery.append(String(item))
            }
        }
        components.scheme = "https"
        components.host = host
        components.port = nil
        components.user = nil
        components.password = nil
        components.percentEncodedPath = path
        components.percentEncodedQuery = keptQuery.isEmpty ? nil : keptQuery.joined(separator: "&")
        if let fragment = components.percentEncodedFragment, fragment.hasPrefix("/") {
            components.percentEncodedFragment = fragment
        } else {
            components.percentEncodedFragment = nil
        }
        guard let result = components.url?.absoluteString, result.count <= 2048 else { return nil }
        return result
    }

    private static func isTrackingParameter(_ name: String) -> Bool {
        if name.hasPrefix("utm_") || name.hasPrefix("pk_") { return true }
        return trackingParameters.contains(name)
    }

    private static let trackingParameters: Set<String> = [
        "fbclid", "gclid", "dclid", "msclkid", "yclid", "mc_cid", "mc_eid",
        "igshid", "_gl", "_ga", "_gac",
        // Amazon search-session and affiliate parameters; variant picks
        // such as th/psc/colour/size are deliberately not in this set.
        "ref", "qid", "sr", "sprefix", "keywords", "kwd", "crid", "ascsubtag",
        "tag", "linkcode", "pd_rd_r", "pd_rd_w", "pd_rd_wg", "content-id",
    ]

    static func host(ofSanitizedURL urlString: String) -> String? {
        URL(string: urlString)?.host?.lowercased()
    }

    /// A cleaned page title: whitespace collapsed, a leading
    /// "<host>:" dropped, and a trailing "| <store>" / "– <store>" /
    /// "- <store>" dropped when the matched store is known. Nil when
    /// nothing usable remains. The result is only a starting point for
    /// the editable review field, never an asserted identity.
    static func cleanedTitle(_ raw: String?, host: String?, matchedStoreName: String?) -> String? {
        guard let raw else { return nil }
        var title = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if let host, !host.isEmpty, title.lowercased().hasPrefix(host.lowercased() + ":") {
            title = String(title.dropFirst(host.count + 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let matchedStoreName, !matchedStoreName.isEmpty {
            for separator in [" | ", " – ", " — ", " - "] {
                let suffix = separator + matchedStoreName
                if title.count > suffix.count,
                   title.lowercased().hasSuffix(suffix.lowercased()) {
                    title = String(title.dropLast(suffix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
        }
        guard !title.isEmpty else { return nil }
        while title.utf8.count > 512, !title.isEmpty { title.removeLast() }
        return title.isEmpty ? nil : title
    }

    /// Editable starting name for a URL-only share: the last meaningful
    /// path segment (before a trailing "_p<digits>" or ".html"), with
    /// separators turned into spaces. Pure identifier segments (ASINs,
    /// numeric ids, "dp", …) yield nil, leaving the field for the person
    /// to fill in before Add is enabled.
    static func editableNameFallback(forSanitizedURL urlString: String) -> String? {
        guard let url = URL(string: urlString), let host = url.host, !host.isEmpty else { return nil }
        let segments = url.pathComponents
        var fallback: String?
        for rawSegment in segments {
            var segment = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            if segment.hasSuffix(".html") { segment = String(segment.dropLast(5)) }
            if segment.hasSuffix(".htm") { segment = String(segment.dropLast(4)) }
            if let underscore = segment.lastIndex(of: "_"), underscore > segment.startIndex {
                let tail = segment[segment.index(after: underscore)...]
                // "_123456" numeric ids and "_p123456" store product ids.
                let digits = tail.hasPrefix("p") ? tail.dropFirst() : tail[...]
                if !digits.isEmpty, digits.allSatisfy({ $0.isNumber }) {
                    segment = String(segment[..<underscore])
                }
            }
            let lowered = segment.lowercased()
            if ["dp", "gp", "product", "products", "p", "item", "items", "buy", "shop", ""]
                .contains(lowered) { continue }
            if !segment.isEmpty, segment.allSatisfy({ $0.isNumber }) { continue }
            if segment.count >= 8, segment.allSatisfy({ $0.isUppercase || $0.isNumber }) { continue }
            let cleaned = segment.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "+" })
                .joined(separator: " ")
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard cleaned.count >= 3,
                  cleaned.contains(where: { $0.isLetter }) else { continue }
            fallback = cleaned
        }
        guard var result = fallback else { return nil }
        while result.utf8.count > 512, !result.isEmpty { result.removeLast() }
        return result.isEmpty ? nil : result
    }

    /// The registered store owning `host`, enabled or not.
    static func knownStore(forHost host: String, in knownStores: [ShareKnownStore]) -> ShareKnownStore? {
        let needle = host.lowercased()
        return knownStores.first { store in
            store.hosts.contains { $0.lowercased() == needle }
        }
    }

    /// Exact Amazon Fresh storefront marker (`almBrandId` value decoding
    /// to "Amazon Fresh", observed on amazon.com Fresh product links).
    /// A bare amazon.com product link is generic Amazon evidence only:
    /// Fresh is never inferred from the host, an ASIN, a missing marker,
    /// a conflicting set of markers, or any other brand's marker.
    static let amazonFreshAlmBrandID = "QW1hem9uIEZyZXNo"

    /// Percent-decoded values of every `name` query item (exact,
    /// case-sensitive name) in a sanitized URL, in order.
    static func queryValues(named name: String, inSanitizedURL urlString: String) -> [String] {
        guard let components = URLComponents(string: urlString),
              let query = components.percentEncodedQuery, !query.isEmpty else { return [] }
        return query.split(separator: "&", omittingEmptySubsequences: false).compactMap { item in
            let parts = item.split(separator: "=", maxSplits: 1)
            let rawName = String(parts.first ?? "")
            guard (rawName.removingPercentEncoding ?? rawName) == name else { return nil }
            let rawValue = parts.count > 1 ? String(parts[1]) : ""
            return rawValue.removingPercentEncoding ?? rawValue
        }
    }

    private static func isAmazonHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "amazon.com" || host == "www.amazon.com"
    }

    private static func isInstacartHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "instacart.com" || host == "www.instacart.com"
    }

    /// True only for an amazon.com URL carrying exactly one
    /// `almBrandId` item whose decoded value is the exact Fresh marker.
    static func isAmazonFreshScoped(_ urlString: String) -> Bool {
        guard isAmazonHost(host(ofSanitizedURL: urlString)) else { return false }
        return queryValues(named: "almBrandID", inSanitizedURL: urlString) == [amazonFreshAlmBrandID]
    }

    /// True when an amazon.com URL carries any `almBrandId` item at all
    /// (Fresh, another brand, or conflicting duplicates). Such a link is
    /// scoped to a storefront context ListRunner does not represent as
    /// generic Amazon, so it must never be attributed to Amazon US.
    static func hasAmazonBrandScope(_ urlString: String) -> Bool {
        guard isAmazonHost(host(ofSanitizedURL: urlString)) else { return false }
        return !queryValues(named: "almBrandID", inSanitizedURL: urlString).isEmpty
    }

    /// The single valid Instacart `retailerSlug` of a product URL, or nil
    /// when the slug is missing, empty, duplicated/conflicting, or the
    /// URL is not on instacart.com. Different retailers keep different
    /// slugs even for the same numeric product ID; no retailer is ever
    /// hardcoded or inferred from the product ID.
    static func instacartRetailerSlug(inSanitizedURL urlString: String) -> String? {
        guard isInstacartHost(host(ofSanitizedURL: urlString)) else { return nil }
        let values = queryValues(named: "retailerSlug", inSanitizedURL: urlString)
        guard values.count == 1, let slug = values.first, !slug.isEmpty, slug.count <= 64,
              slug.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return nil }
        return slug
    }

    /// URL-aware known-store matching. Amazon URLs carrying any
    /// `almBrandId` brand scope belong to a storefront context (Fresh or
    /// another brand), never to generic Amazon US while no scoped store
    /// is registered, so they match no known store and fall back
    /// explicitly. Every other URL keeps plain host matching.
    static func knownStore(forSanitizedURL urlString: String,
                           in knownStores: [ShareKnownStore]) -> ShareKnownStore? {
        if hasAmazonBrandScope(urlString) { return nil }
        guard let host = host(ofSanitizedURL: urlString) else { return nil }
        return knownStore(forHost: host, in: knownStores)
    }

    /// Whether a browser product with no matched enabled destination
    /// should preselect the explicit Inbox fallback instead of guessing
    /// the first available list. Scoped cases only: an Amazon brand-scope
    /// link (Fresh or another brand), or an Instacart product page whose
    /// retailer context lives in the URL. Everything else keeps the
    /// existing last-used/first destination preference.
    static func prefersInboxFallback(forSanitizedURL urlString: String,
                                     matchedDestinationID: UUID?) -> Bool {
        guard matchedDestinationID == nil else { return false }
        if hasAmazonBrandScope(urlString) { return true }
        guard isInstacartHost(host(ofSanitizedURL: urlString)),
              URL(string: urlString)?.path.hasPrefix("/products/") == true else { return false }
        return true
    }

    /// App-side origin guard for scoped links. An Amazon brand-scope URL
    /// never earns a generic Amazon origin, and an Instacart product URL
    /// without exactly one valid retailer slug never earns an Instacart
    /// origin; the sanitized link is still kept on a plain item.
    static func scopedContextBlocksGenericOrigin(forSanitizedURL urlString: String) -> Bool {
        if hasAmazonBrandScope(urlString) { return true }
        guard isInstacartHost(host(ofSanitizedURL: urlString)),
              URL(string: urlString)?.path.hasPrefix("/products/") == true else { return false }
        return instacartRetailerSlug(inSanitizedURL: urlString) == nil
    }

    /// The enabled destination for a known store, when it is offered.
    static func destination(for knownStore: ShareKnownStore?,
                            in destinations: [ShareImportDestination]) -> ShareImportDestination? {
        guard let knownStore else { return nil }
        return destinations.first { $0.storeID == knownStore.storeID }
    }

    /// Destinations offered for a browser product. When no enabled
    /// destination matches the page's store (the store is off or
    /// unregistered, or nothing is enabled at all) and Inbox is not
    /// already offered, an explicit Inbox destination is appended so
    /// the person always has somewhere usable to save the exact link
    /// without silently enabling any store. Inbox being offered while
    /// on is the ordinary destination entry, never a duplicate.
    static func effectiveDestinations(_ destinations: [ShareImportDestination],
                                      inboxListID: UUID?,
                                      matchedDestinationID: UUID?) -> [ShareImportDestination] {
        guard let inboxListID, matchedDestinationID == nil,
              !destinations.contains(where: { $0.id == inboxListID }) else { return destinations }
        return destinations + [ShareImportDestination(id: inboxListID, name: "Inbox", rgb: nil)]
    }
}

struct ShareTextItem: Equatable, Sendable {
    var rawLines: [String]
    var name: String
    var amount: Double?
    var unit: String?
    /// False only when every raw line behind this item is a heading line
    /// (a note title or Title/Heading/Subheading-styled line).
    var startsTicked: Bool = true

    var grocery: ParsedGrocery { ParsedGrocery(name: name, amount: amount, unit: unit) }

    var quantityText: String {
        let amount = amount.map(formatGroceryAmount) ?? "1"
        return [amount, unit].compactMap { $0 }.joined(separator: " ")
    }
}

enum ShareTextParser {
    // Common list markers at the start of a line, optionally combined
    // ("- [ ] milk", "1. milk", "• milk"). A trailing space is required after
    // numbering so decimals such as "3.14 milk" are left alone.
    private static let markerPattern =
        #"^(?:\s*(?:[-*•◦–—]|☐|☑|✓|\[\s*(?:x|X| )\s*\]|\d{1,3}\s*[.)])\s+)+"#

    static func cleanedLine(_ raw: String) -> String {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = try? NSRegularExpression(pattern: markerPattern) {
            let range = NSRange(line.startIndex..., in: line)
            if let match = regex.firstMatch(in: line, range: range),
               let matched = Range(match.range, in: line) {
                line.removeSubrange(matched)
            }
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func lines(in text: String) -> [String] {
        guard ShareTextDecoding.readableText(text) != nil else { return [] }
        return text.components(separatedBy: .newlines)
            .map(cleanedLine)
            .filter { !$0.isEmpty && ShareTextDecoding.readableText($0) != nil }
    }

    /// One item per non-blank line; commas never split a line (the same rule
    /// PaprikaImportPlanner applies to reminder titles). Lines the ingredient
    /// parser cannot read are dropped. Duplicates within one share merge the
    /// way ShoppingLists.stageAdd would merge them into an empty list.
    /// `headingLines` indexes the text's newline-separated lines (blanks
    /// included): an item built only from heading lines starts unticked.
    /// Category/section headings, checked lines and items under a
    /// crossed-off heading also start unticked (see sectionHeader).
    static func items(in text: String, parser: IngredientParser,
                      headingLines: Set<Int> = []) -> [ShareTextItem] {
        guard ShareTextDecoding.readableText(text) != nil else { return [] }
        let indexed = text.components(separatedBy: .newlines).enumerated().map { ($0, $1) }
        return items(indexedLines: indexed, parser: parser, headingLines: headingLines)
    }

    static func items(fromLines rawLines: [String], parser: IngredientParser,
                      headingLines: Set<Int> = []) -> [ShareTextItem] {
        items(indexedLines: rawLines.enumerated().map { ($0, $1) },
              parser: parser, headingLines: headingLines)
    }

    // A checkbox marker that means the line is already checked/crossed off
    // in the source app (OurGroceries, Notes checklist, markdown lists):
    // "- [x] milk", "☑ milk", "✓ milk". Unchecked markers (☐, "- [ ]")
    // stay ordinary ticked lines; cleanedLine strips either kind.
    private static let checkedLinePattern =
        #"^\s*(?:[-*•◦–—]\s*)?(?:☑|✓|✔|\[\s*[xX]\s*\])"#

    static func isCheckedLine(_ raw: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: checkedLinePattern) else { return false }
        let range = NSRange(raw.startIndex..., in: raw)
        return regex.firstMatch(in: raw, range: range) != nil
    }

    private enum SectionHeader {
        case category
        case crossedOff
    }

    // Section headings a source app puts in shared text. OurGroceries
    // groups a shared list by category and puts crossed-off items in their
    // own section; both kinds of line start unticked in the review (the
    // header itself, and every item under a crossed-off heading), so only
    // still-needed items are added unless the person ticks more.
    private static let crossedOffHeaders: Set<String> = [
        "crossed off", "crossed-off", "crossed off items", "checked off",
        "checked-off", "completed", "already bought",
    ]
    private static let categoryHeaders: Set<String> = [
        "produce", "dairy", "meat", "seafood", "bakery", "deli", "frozen",
        "pantry", "beverages", "drinks", "snacks", "household",
        "health & beauty", "health and beauty", "pets", "baby",
        "international", "other", "uncategorised", "uncategorized",
    ]

    private static func sectionHeader(for cleanedLine: String,
                                      hasFollowingContent: Bool) -> SectionHeader? {
        var normalized = cleanedLine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasSuffix(":") {
            normalized = String(normalized.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        if crossedOffHeaders.contains(normalized) { return .crossedOff }
        if hasFollowingContent, categoryHeaders.contains(normalized) { return .category }
        // Any short "Heading:" line is a section heading in shared text.
        if cleanedLine.hasSuffix(":"), normalized.count <= 40,
           normalized.split(separator: " ").count <= 4,
           normalized.contains(where: { $0.isLetter }) {
            return .category
        }
        return nil
    }

    private static func items(indexedLines: [(index: Int, line: String)], parser: IngredientParser,
                              headingLines: Set<Int>) -> [ShareTextItem] {
        var items: [ShareTextItem] = []
        var inCrossedOffSection = false
        for position in indexedLines.indices {
            let (lineIndex, rawLine) = indexedLines[position]
            var line = cleanedLine(rawLine)
            guard !line.isEmpty, ShareTextDecoding.readableText(line) != nil else { continue }
            let hasFollowingContent = indexedLines[position...].contains { pair in
                pair.0 > position && !pair.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let header = sectionHeader(for: line, hasFollowingContent: hasFollowingContent)
            if let header {
                inCrossedOffSection = header == .crossedOff
                if line.hasSuffix(":") {
                    line = String(line.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            let startsTickedLine = !headingLines.contains(lineIndex)
                && !isCheckedLine(rawLine) && !inCrossedOffSection && header == nil
            guard let grocery = parser.parseRecord(line)?.grocery else { continue }
            // Same duplicate rule ShoppingLists.stageAdd applies: matching
            // names merge when units match or either side has no amount.
            if let index = items.firstIndex(where: { item in
                normalizedName(item.name) == normalizedName(grocery.name)
                    && (normalizedUnit(item.unit) == normalizedUnit(grocery.unit)
                        || item.amount == nil || grocery.amount == nil)
            }) {
                items[index].rawLines.append(line)
                if startsTickedLine { items[index].startsTicked = true }
                if let amount = grocery.amount {
                    if items[index].amount == nil { items[index].unit = grocery.unit ?? items[index].unit }
                    items[index].amount = (items[index].amount ?? 0) + amount
                }
            } else {
                items.append(ShareTextItem(rawLines: [line], name: grocery.name,
                                           amount: grocery.amount, unit: grocery.unit,
                                           startsTicked: startsTickedLine))
            }
        }
        return items
    }

    /// The ingredient-parser entries an ingested request produces. The app
    /// re-parses the stored raw lines so the bundled dictionary in the app,
    /// not the extension's preview copy, decides the saved items.
    static func entries(fromLines rawLines: [String], parser: IngredientParser) -> [ParsedGrocery] {
        rawLines.compactMap { rawLine in
            let line = cleanedLine(rawLine)
            guard !line.isEmpty, ShareTextDecoding.readableText(line) != nil else { return nil }
            return parser.parseRecord(line)?.grocery
        }
    }

    private static func normalizedName(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private static func normalizedUnit(_ unit: String?) -> String {
        unit?.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased() ?? ""
    }
}

/// One JSON file per share in a shared directory. The file name is the
/// request UUID, which makes ingestion idempotent: a file is deleted only
/// after its items were saved, and a retried file can be recognised.
struct ShareImportQueue {
    let directory: URL

    init(directory: URL) { self.directory = directory }

    func enqueue(_ request: ShareImportRequest) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(request).write(to: url(for: request.id), options: .atomic)
    }

    func pending() -> [ShareImportRequest] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { try? decoder.decode(ShareImportRequest.self, from: Data(contentsOf: $0)) }
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    func remove(id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    func retarget(id: UUID, to destinationListID: UUID) throws {
        guard let request = pending().first(where: { $0.id == id }) else { return }
        try enqueue(ShareImportRequest(id: request.id, createdAt: request.createdAt,
                                       destinationListID: destinationListID, lines: request.lines,
                                       browserProduct: request.browserProduct))
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }
}
