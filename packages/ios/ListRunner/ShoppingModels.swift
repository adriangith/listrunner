import CryptoKit
import Foundation
import SwiftData

enum GroceryStatus: String, Codable, CaseIterable {
    case pending = "Pending"
    case added = "Added"
    case skipped = "Skipped"
}

// One row per (item, list): an item on Coles and Woolworths has two
// memberships, each holding that list's own position. The `id` is derived
// deterministically from the item and list so the pair is unique in storage;
// every mutation path still checks membership before inserting.
@Model
final class GroceryMembership {
    @Attribute(.unique) var id: UUID
    var listID: UUID
    var position: Int
    var item: GroceryItem?

    init(item: GroceryItem, listID: UUID, position: Int) {
        self.id = Self.membershipID(itemID: item.id, listID: listID)
        self.listID = listID
        self.position = position
        self.item = item
    }

    static func membershipID(itemID: UUID, listID: UUID) -> UUID {
        // Deterministic across launches: the same (item, list) pair always
        // derives the same membership identity.
        let seed = Data("\(itemID.uuidString)/\(listID.uuidString)".utf8)
        let digest = SHA256.hash(data: seed)
        let bytes = Array(digest.prefix(16))
        let padded = bytes + Array(repeating: 0, count: max(0, 16 - bytes.count))
        return UUID(uuid: (padded[0], padded[1], padded[2], padded[3], padded[4], padded[5],
                           padded[6], padded[7], padded[8], padded[9], padded[10], padded[11],
                           padded[12], padded[13], padded[14], padded[15]))
    }
}

@Model
final class GroceryItem {
    @Attribute(.unique) var id: UUID
    var name: String
    var searchTerm: String
    var quantityAmount: Double?
    var quantityUnit: String?
    var statusRawValue: String
    var position: Int
    var listID: UUID? = nil
    var paprikaReminderID: String? = nil
    // Website products stay with the store whose site they were picked on.
    // Older items have no recorded origin and are treated as typed items.
    var originStoreID: String? = nil
    // Sanitized product-page URL for items shared from a browser (schema
    // V7). In-app website picks still store no URL and reopen by search;
    // a browser-shared item carries the exact link the person shared so
    // it can reopen that page. Like `paprikaReminderID`, it never syncs.
    var productURL: String? = nil
    var statusRevision: UUID? = nil
    var widgetTickRevision: UUID? = nil
    var widgetPreviousStatusRevision: UUID? = nil
    var widgetReminderWritePending: Bool? = nil
    @Relationship(deleteRule: .cascade, inverse: \GroceryMembership.item)
    var memberships: [GroceryMembership] = []

    var status: GroceryStatus {
        get { GroceryStatus(rawValue: statusRawValue) ?? .pending }
        set {
            guard statusRawValue != newValue.rawValue else { return }
            statusRawValue = newValue.rawValue
            statusRevision = UUID()
        }
    }

    init(name: String, amount: Double? = nil, unit: String? = nil, position: Int = 0, listID: UUID? = nil) {
        self.id = UUID()
        self.name = name
        self.searchTerm = name
        self.quantityAmount = amount
        self.quantityUnit = unit
        self.statusRawValue = GroceryStatus.pending.rawValue
        self.position = position
        self.listID = listID
    }

    var displayQuantity: String {
        let amount = quantityAmount.map(Self.formatAmount) ?? "1"
        return [amount, quantityUnit].compactMap { $0 }.joined(separator: " ")
    }

    private static func formatAmount(_ value: Double) -> String {
        formatGroceryAmount(value)
    }
}

extension GroceryItem {
    // Membership rows are authoritative. The legacy `listID`/`position` pair
    // stays in the schema as migration input, mirrors the first membership as
    // a fallback for rows written before this change (fixtures, a mid-upgrade
    // crash), and is normalized after every membership change. SwiftData
    // keeps a pending-deleted membership in the relationship until the save
    // processes it, so live reads exclude deleted rows.
    var liveMemberships: [GroceryMembership] {
        memberships.filter { !$0.isDeleted }
    }

    var listIDs: [UUID] {
        let ids = liveMemberships.map(\.listID)
        return ids.isEmpty ? [listID].compactMap { $0 } : ids
    }

    var isShared: Bool { listIDs.count > 1 }

    func membership(in listID: UUID) -> GroceryMembership? {
        liveMemberships.first { $0.listID == listID }
    }

    // Position within one list: the membership's own value, or the legacy
    // field for rows that have not received a membership yet.
    func sortPosition(in listID: UUID) -> Int {
        membership(in: listID)?.position ?? position
    }

    // Display names of the item's other lists, for row captions.
    func otherListNames(excluding listID: UUID?) -> [String] {
        otherListNames(excluding: listID, ownersByListID: Dictionary(
            uniqueKeysWithValues: ListOwner.all.map { ($0.listID, $0) }))
    }

    // Row-aware variant: separate shared lists resolve through stored
    // rows, so captions can name them ("Also in Woolworths · Sam").
    func otherListNames(excluding listID: UUID?, ownersByListID: [UUID: ListOwner]) -> [String] {
        listIDs
            .filter { $0 != listID }
            .compactMap { ownersByListID[$0]?.displayName ?? ListOwner(listID: $0)?.displayName }
    }
}

enum GroceryParser {
    private static let units: Set<String> = [
        "g", "kg", "mg", "ml", "l", "oz", "lb", "lbs", "cans", "can", "tins", "tin",
        "packs", "pack", "packets", "bunches", "bunch", "bags", "bag", "bottles", "bottle",
        "dozen", "pieces", "piece", "cartons", "carton", "jars", "jar",
        "cups", "cup"
    ]
    private static let preparationNotes = #"\s+(?:drained and rinsed|rinsed and drained|thinly sliced|finely chopped|roughly chopped|whisked|beaten|divided|melted|softened|at room temperature|to taste|freshly ground|freshly grated|coarsely ground)\b.*$"#

    static func parse(_ input: String) -> [ParsedGrocery] {
        input
            .components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: ",;\t")))
            .compactMap(parseEntry)
    }

    private static func parseEntry(_ raw: String) -> ParsedGrocery? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: #"^[\s•·\-–—]+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !text.isEmpty else { return nil }

        // Recipe imports often put a package size before the ingredient and
        // preparation instructions after it: “(15 ounce) cans beans, drained”.
        if let captures = captures(in: text, pattern: #"^\((\d+(?:\.\d+)?)\s*(ounce|ounces|oz|g|kg|ml|l)\)\s*(cans?|tins?)\s+(.+)$"#),
           let packSize = Double(captures[0]) {
            let count = captures[2].lowercased().hasSuffix("s") ? 2.0 : 1.0
            let name = cleanName(captures[3])
            if !name.isEmpty {
                return ParsedGrocery(name: name, amount: count, unit: "\(format(packSize)) \(canonicalUnit(captures[1])) \(count == 1 ? captures[2].lowercased() : captures[2].lowercased())")
            }
        }

        // Recipe phrasing may spell out the unit before the ingredient. A
        // bare unit means one; a numeric prefix is handled below.
        if let captures = captures(in: text, pattern: #"^(tablespoons?|tbsp|tbs|teaspoons?|tsp)\s+(.+)$"#) {
            let name = cleanName(captures[1])
            if !name.isEmpty { return ParsedGrocery(name: name, amount: 1, unit: canonicalMeasure(captures[0])) }
        }

        let multiplier = text.range(of: #"^(\d+(?:\.\d+)?)\s*x\s+(.+)$"#, options: [.regularExpression, .caseInsensitive])
        if let range = multiplier, let match = text[range].range(of: #"^\d+(?:\.\d+)?"#, options: .regularExpression),
           let amount = Double(text[match]) {
            let remainder = String(text[match.upperBound...]).dropFirst().trimmingCharacters(in: .whitespaces)
            return ParsedGrocery(name: String(remainder), amount: amount, unit: nil)
        }

        if let captures = captures(in: text, pattern: #"^(\d+(?:\.\d+)?)\s+(tablespoons?|tbsp|tbs|teaspoons?|tsp)\s+(.+)$"#),
           let amount = Double(captures[0]) {
            return ParsedGrocery(name: cleanName(captures[2]), amount: amount, unit: canonicalMeasure(captures[1]))
        }

        if let captures = captures(in: text, pattern: #"^(\d+(?:\.\d+)?)\s+(.+)$"#),
           let amount = Double(captures[0]) {
            let remainder = captures[1].trimmingCharacters(in: .whitespaces)
            let firstSpace = remainder.firstIndex(where: \.isWhitespace)
            let firstWord = firstSpace.map { String(remainder[..<$0]).lowercased() } ?? remainder.lowercased()
            if units.contains(firstWord), let firstSpace {
                let name = remainder[remainder.index(after: firstSpace)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { return ParsedGrocery(name: cleanName(name), amount: amount, unit: firstWord) }
            }
            return ParsedGrocery(name: cleanName(remainder), amount: amount, unit: nil)
        }

        // Compact measure forms, e.g. 500g mince or 1.5L milk.
        if let captures = captures(in: text, pattern: #"^(\d+(?:\.\d+)?)(g|kg|mg|ml|l|oz|lbs?|cans?|tins?|packs?)\s+(.+)$"#),
           let amount = Double(captures[0]) {
            return ParsedGrocery(name: cleanName(captures[2]), amount: amount, unit: captures[1].lowercased())
        }

        return ParsedGrocery(name: cleanName(text), amount: nil, unit: nil)
    }

    private static func cleanName(_ value: String) -> String {
        value.replacingOccurrences(of: #"^freshly grated\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*,?\s*(?:drained and rinsed|rinsed and drained|thinly sliced|finely chopped|roughly chopped|whisked|beaten|divided|melted|softened|at room temperature|to taste|freshly ground|freshly grated|coarsely ground)\b.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func canonicalMeasure(_ value: String) -> String {
        let unit = value.lowercased()
        return ["tablespoon", "tablespoons", "tbsp", "tbs"].contains(unit) ? "tbsp" : "tsp"
    }

    private static func canonicalUnit(_ value: String) -> String {
        ["ounce", "ounces"].contains(value.lowercased()) ? "oz" : value.lowercased()
    }

    private static func format(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    private static func captures(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            guard let range = Range(match.range(at: index), in: text) else { return "" }
            return String(text[range])
        }
    }

    static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .lowercased()
    }
}

// Previous-entry suggestions for the add-products field. Pure and
// on-device: candidates come from items currently on the device plus the
// entry history below, so cleared or deleted items can still be suggested.
// Matching is a case-insensitive prefix of the whole name first, then a
// prefix of any word in the name. Ranking is match tier, then frequency,
// then recency (entry-history sequence, else addition-promotion rank).
enum ItemSuggestions {
    struct Candidate: Equatable {
        let name: String
        let useCount: Int
        let historySequence: Int?
        let promotionRank: Int?
    }

    struct ExistingItem {
        let name: String
        let promotionRank: Int?
    }

    static let defaultLimit = 6

    // Merge history and current items by normalized name. History keeps its
    // own count/sequence; current items add one use per list occurrence and
    // their best (lowest) promotion rank.
    static func candidates(history: [ItemEntryHistory.Entry],
                           existing: [ExistingItem]) -> [Candidate] {
        var byKey: [String: Candidate] = [:]
        var order: [String] = []
        func add(name: String, count: Int, sequence: Int?, rank: Int?) {
            let key = GroceryParser.normalizedName(name)
            guard !key.isEmpty else { return }
            if var current = byKey[key] {
                current = Candidate(name: current.name,
                                    useCount: current.useCount + count,
                                    historySequence: sequence ?? current.historySequence,
                                    promotionRank: rank.map { min($0, current.promotionRank ?? Int.max) }
                                        ?? current.promotionRank)
                byKey[key] = current
            } else {
                byKey[key] = Candidate(name: name, useCount: count,
                                       historySequence: sequence, promotionRank: rank)
                order.append(key)
            }
        }
        for entry in history {
            add(name: entry.name, count: entry.count, sequence: entry.sequence, rank: nil)
        }
        for item in existing {
            add(name: item.name, count: 1, sequence: nil, rank: item.promotionRank)
        }
        return order.compactMap { byKey[$0] }
    }

    // The text after the last product separator (comma, semicolon, tab or
    // newline), trimmed. This is the segment suggestions match and replace;
    // earlier segments in a multi-product draft are left untouched.
    static func currentSegment(in text: String) -> String {
        segmentRange(in: text).map { String(text[$0]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }

    static func applying(suggestion: String, to text: String) -> String {
        guard let range = segmentRange(in: text) else { return suggestion }
        let prefix = text[..<range.lowerBound]
        return "\(prefix)\(suggestion)"
    }

    private static func segmentRange(in text: String) -> Range<String.Index>? {
        let separators: Set<Character> = [",", ";", "\t", "\n"]
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            if separators.contains(text[index]) {
                start = text.index(after: index)
            }
            index = text.index(after: index)
        }
        // Preserve whitespace before the typed segment when replacing, so
        // "milk,   bu" becomes "milk,   Butter" rather than losing the gap.
        while start < text.endIndex, text[start] == " " {
            start = text.index(after: start)
        }
        return start..<text.endIndex
    }

    static func suggestions(query: String, candidates: [Candidate], limit: Int = defaultLimit) -> [String] {
        let needle = GroceryParser.normalizedName(query)
        guard !needle.isEmpty, limit > 0 else { return [] }
        var ranked: [(tier: Int, candidate: Candidate)] = []
        for candidate in candidates {
            let name = GroceryParser.normalizedName(candidate.name)
            guard !name.isEmpty, name != needle else { continue }
            let tier: Int
            if name.hasPrefix(needle) {
                tier = 0
            } else if name.split(separator: " ").contains(where: { $0.hasPrefix(needle) }) {
                tier = 1
            } else {
                continue
            }
            ranked.append((tier, candidate))
        }
        ranked.sort { left, right in
            if left.tier != right.tier { return left.tier < right.tier }
            if left.candidate.useCount != right.candidate.useCount {
                return left.candidate.useCount > right.candidate.useCount
            }
            switch (left.candidate.historySequence, right.candidate.historySequence) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            switch (left.candidate.promotionRank, right.candidate.promotionRank) {
            case let (l?, r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            return left.candidate.name.localizedStandardCompare(right.candidate.name) == .orderedAscending
        }
        return Array(ranked.prefix(limit)).map(\.candidate.name)
    }
}

// Counts and recency for manually entered names, kept on-device in the
// same defaults suite as other preferences (so Reset Local Data clears it
// and UI-test sessions stay isolated). Only successful manual adds are
// recorded; imports and website products suggest through current items.
struct ItemEntryHistory {
    static let storageKey = "itemEntryHistory.v1"
    static let maximumEntries = 500

    struct Entry: Codable, Equatable {
        var name: String
        var count: Int
        var sequence: Int
    }

    static func load(defaults: UserDefaults = .standard) -> [Entry] {
        guard let data = defaults.data(forKey: storageKey),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries
    }

    static func record(names: [String], defaults: UserDefaults = .standard) {
        var entries = load(defaults: defaults)
        var nextSequence = (entries.map(\.sequence).max() ?? 0) + 1
        for rawName in names {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = GroceryParser.normalizedName(name)
            guard !key.isEmpty else { continue }
            if let index = entries.firstIndex(where: { GroceryParser.normalizedName($0.name) == key }) {
                entries[index].count += 1
                entries[index].sequence = nextSequence
            } else {
                entries.append(Entry(name: name, count: 1, sequence: nextSequence))
            }
            nextSequence += 1
        }
        if entries.count > maximumEntries {
            entries = Array(entries.sorted { $0.sequence > $1.sequence }.prefix(maximumEntries))
        }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

func sentenceCase(_ value: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.first else { return trimmed }
    var result = String(first).uppercased() + String(trimmed.dropFirst())
    result = result.replacingOccurrences(of: #"\bbbq\b"#, with: "BBQ", options: [.regularExpression, .caseInsensitive])
    return result
}
