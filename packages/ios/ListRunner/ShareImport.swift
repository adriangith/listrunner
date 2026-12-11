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
}

struct ShareImportSnapshot: Codable, Equatable, Sendable {
    let destinations: [ShareImportDestination]
    let preferredListID: UUID?
}

/// Destination preference, following plan.md: the last share destination,
/// else the last-used Add destination (the snapshot's preferred list), else
/// the first available entry. Pure UUID logic so both targets share it.
enum ShareImportDestinationChoice {
    static func preferredID(lastAddListID: UUID?, availableListIDs: [UUID]) -> UUID? {
        if let lastAddListID, availableListIDs.contains(lastAddListID) { return lastAddListID }
        return availableListIDs.first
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

    private static func text(fromKeyedArchive data: Data) -> String? {
        let isBinaryPlist = data.count >= 8 && data.prefix(8).elementsEqual("bplist00".utf8)
        let isXMLPlist = data.count >= 5 && data.prefix(5).elementsEqual("<?xml".utf8)
        guard isBinaryPlist || isXMLPlist,
              let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = false
        defer { unarchiver.finishDecoding() }
        if let string = unarchiver.decodeObject(of: NSString.self, forKey: "root") {
            return string as String
        }
        if let attributed = unarchiver.decodeObject(of: NSAttributedString.self, forKey: "root") {
            return attributed.string
        }
        if let array = unarchiver.decodeObject(of: NSArray.self, forKey: "root") {
            let strings = array.compactMap { $0 as? NSString }.map { $0 as String }
            if !strings.isEmpty { return strings.joined(separator: "\n") }
        }
        if let dictionary = unarchiver.decodeObject(of: NSDictionary.self, forKey: "root") {
            for key in ["root", "string", "text", "value"] {
                if let string = dictionary[key] as? NSString { return string as String }
                if let attributed = dictionary[key] as? NSAttributedString { return attributed.string }
            }
            let strings = dictionary.allValues.compactMap { $0 as? NSString }
            if strings.count == 1, let only = strings.first { return only as String }
        }
        return nil
    }
}

struct ShareImportRequest: Codable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let destinationListID: UUID
    let lines: [String]
}

struct ShareTextItem: Equatable, Sendable {
    var rawLines: [String]
    var name: String
    var amount: Double?
    var unit: String?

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
    static func items(in text: String, parser: IngredientParser) -> [ShareTextItem] {
        items(fromLines: lines(in: text), parser: parser)
    }

    static func items(fromLines rawLines: [String], parser: IngredientParser) -> [ShareTextItem] {
        var items: [ShareTextItem] = []
        for rawLine in rawLines {
            let line = cleanedLine(rawLine)
            guard !line.isEmpty, ShareTextDecoding.readableText(line) != nil,
                  let grocery = parser.parseRecord(line)?.grocery else { continue }
            // Same duplicate rule ShoppingLists.stageAdd applies: matching
            // names merge when units match or either side has no amount.
            if let index = items.firstIndex(where: { item in
                normalizedName(item.name) == normalizedName(grocery.name)
                    && (normalizedUnit(item.unit) == normalizedUnit(grocery.unit)
                        || item.amount == nil || grocery.amount == nil)
            }) {
                items[index].rawLines.append(line)
                if let amount = grocery.amount {
                    if items[index].amount == nil { items[index].unit = grocery.unit ?? items[index].unit }
                    items[index].amount = (items[index].amount ?? 0) + amount
                }
            } else {
                items.append(ShareTextItem(rawLines: [line], name: grocery.name,
                                           amount: grocery.amount, unit: grocery.unit))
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
                                       destinationListID: destinationListID, lines: request.lines))
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }
}
