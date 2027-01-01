import Foundation

private struct Fixture: Decodable {
    let input: String
    let expectedName: String
    let expectedQuantity: String
    let expectedIngredientID: String?
    let expectedDisposition: String?
    let expectedPreparation: [String]?
    let expectedUnmatched: [String]?
    let expectedGroceryAmount: Double?
    let expectedGroceryUnit: String?
}

@main
struct IngredientParserTests {
    static func main() throws {
        guard CommandLine.arguments.count >= 3 else {
            fputs("usage: IngredientParserTests <dictionary.json> <fixtures.json> [more-fixtures.json ...]\n", stderr)
            exit(2)
        }
        let dictionaryData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let fixtures = try CommandLine.arguments.dropFirst(2).flatMap { path in
            try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
        let dictionary = try IngredientDictionary(data: dictionaryData)
        let parser = IngredientParser(dictionary: dictionary)
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL") \(label)")
            if !condition { failures += 1 }
        }

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        check((try? decoder.decode(IngredientDictionary.self, from: encoder.encode(dictionary))) == dictionary,
              "dictionary Codable round trip")
        if let result = parser.parseRecord("1/3 cup freshly grated romano") {
            check((try? decoder.decode(IngredientParseResult.self, from: encoder.encode(result))) == result,
                  "parse result Codable round trip")
            check(result.parserVersion == IngredientParser.version && result.dictionaryVersion == dictionary.version,
                  "result carries parser and dictionary versions")
        } else {
            check(false, "parse result Codable round trip")
        }

        let fallback = IngredientParser(dictionary: IngredientDictionary.loadOrNil(Data("not json".utf8)))
        if let result = fallback.parseRecord("250 g mystery ingredient") {
            check(result.dictionaryVersion == nil && result.ingredientID == nil
                && result.displayName == "mystery ingredient"
                && quantityDescription(result.quantity) == "measure:250:g",
                  "invalid dictionary falls back to quantity-only parsing and preserves unknown name")
        } else {
            check(false, "invalid dictionary falls back to quantity-only parsing and preserves unknown name")
        }

        let invalidModifier = Data(#"{"version":1,"ingredients":[{"id":"x","name":"X","aliases":[],"modifiers":[" "]}]}"#.utf8)
        check(IngredientDictionary.loadOrNil(invalidModifier) == nil, "empty modifier rejected")
        let duplicateModifier = Data(#"{"version":1,"ingredients":[{"id":"x","name":"X","aliases":[],"modifiers":["low salt","LOW   SALT"]}]}"#.utf8)
        check(IngredientDictionary.loadOrNil(duplicateModifier) == nil, "duplicate normalized modifier rejected")
        check(IngredientDictionary.loadOrNil(Data(#"{"version":0,"ingredients":[]}"#.utf8)) == nil,
              "nonpositive dictionary version rejected")
        let preservationCases: [(String, String, Double?)] = [
            ("taco shells", "taco shells", nil), ("12 taco shells", "taco shells", 12),
            ("rice cakes", "rice cakes", nil), ("gluten-free bread", "gluten-free bread", nil),
            ("lemon detergent", "lemon detergent", nil), ("soy  milk", "Soy milk", nil),
            ("2% lactose-free milk", "2% lactose-free milk", nil),
            ("lactose-free 2% milk", "Lactose-free 2% milk", nil),
            ("gluten-free wholemeal penne", "Gluten-free wholemeal penne", nil),
            ("wholemeal gluten-free penne", "Wholemeal gluten-free penne", nil),
            ("500 g diced jackfruit", "diced jackfruit", 500),
            ("250 g minced seitan", "minced seitan", 250),
            ("500 g unmelted candy", "unmelted candy", 500),
            ("2x apples", "Apples", 2), ("2 x apples", "Apples", 2),
            ("1.5 apples", "Apples", 1.5), ("½ apples", "Apples", 0.5),
            ("2 chairs", "chairs", 2), ("2 large eggs", "large eggs", 2),
            ("2 organic apples", "organic apples", 2),
            ("2 x 400 g cans organic tomatoes", "organic tomatoes", 2),
            ("1/0 g milk", "1/0 g milk", nil),
            ("999999999999999999999 g milk", "999999999999999999999 g milk", nil),
            ("L plates", "L plates", nil), ("cup holder", "cup holder", nil),
            ("can opener", "can opener", nil),
            ("milkshake milk", "milkshake milk", nil)
        ]
        for (source, name, amount) in preservationCases {
            let result = parser.parseRecord(source)
            check(result?.grocery.name == name && result?.grocery.amount == amount,
                  "source preservation: \(source) → \(result?.grocery.name ?? "nil")")
            check(result?.originalText == source && result?.displayName.isEmpty == false,
                  "nonempty name and original source retained: \(source)")
        }
        for source in ["500 g diced jackfruit", "250 g minced seitan", "2 chairs"] {
            check(fallback.parseRecord(source)?.grocery.name == parser.parseRecord(source)?.grocery.name,
                  "dictionary-free preservation: \(source)")
        }
        for (source, name) in [("2 eggs, beaten with milk", "Eggs"), ("1 onion, diced with garlic", "Onion")] {
            check(parser.parseList(source).map(\.displayName) == [name], "recipe clause stays attached: \(source)")
            check(parser.parseRecord(source)?.grocery.amount == (name == "Eggs" ? 2 : 1), "recipe quantity: \(source)")
        }
        check(parser.parseList("milk, mystery fizz").map(\.displayName) == ["Milk", "mystery fizz"], "mixed Reminder list preserved")
        check(parser.parseList("milk, minced beef").map(\.displayName) == ["Milk", "Beef mince"], "leading preparation modifier starts a real item")
        check(parser.parseRecord("rice diced tomatoes")?.displayName == "rice diced tomatoes", "unseparated product references are not discarded as preparation")
        check(parser.parseRecord("1 dozen eggs")?.grocery.unit == "dozen", "dozen quantity is retained without unit conversion")
        check(parser.parseRecord("milk (lactose-free)")?.displayName == "Milk (lactose-free)", "parenthetical qualifiers are not duplicated")
        check(parser.parseGroceries("taco shells\npasta shells").map(\.name) == ["taco shells", "Pasta shells"], "distinct shell products survive import adapter")
        check(parser.parseRecord("coconut cream")?.displayName == "Coconut cream", "cream is not milk")
        check(parser.parseRecord("cinnamon stick")?.displayName != parser.parseRecord("ground cinnamon")?.displayName, "whole and ground cinnamon distinct")
        check(parser.parseRecord("milkshake milk")?.ingredientID == "milk", "later boundary-valid occurrence found")
        check(parser.parseRecord("milkshake milk")?.ingredientRange?.location == 10, "range metadata identifies the boundary-valid occurrence")
        let largePackage = parser.parseRecord("1 x 9223372036854775807 g cans tomatoes")
        check(largePackage?.grocery.unit?.contains("g can") == true, "large package conversion does not trap")
        check(largePackage?.grocery.parseResult == largePackage, "add adapter retains parse provenance")
        check(formatGroceryAmount(Double(Int64.max)).isEmpty == false
              && !formatGroceryAmount(.infinity).isEmpty, "amount formatting handles numeric boundaries without trapping")
        for fixture in fixtures {
            guard let result = parser.parseRecord(fixture.input) else {
                print("FAIL \(fixture.input) → no result")
                failures += 1
                continue
            }
            let actual = quantityDescription(result.quantity)
            let passed = result.displayName == fixture.expectedName && actual == fixture.expectedQuantity
                && (fixture.expectedIngredientID.map { result.ingredientID == $0 } ?? true)
                && (fixture.expectedDisposition.map { result.disposition.rawValue == $0 } ?? true)
                && (fixture.expectedPreparation.map { result.omittedPreparation == $0 } ?? true)
                && (fixture.expectedUnmatched.map { result.unmatchedText == $0 } ?? true)
                && (fixture.expectedGroceryAmount.map { result.grocery.amount == $0 } ?? true)
                && (fixture.expectedGroceryUnit.map { result.grocery.unit == $0 } ?? true)
            print("\(passed ? "PASS" : "FAIL") \(fixture.input) → \(result.displayName) [\(actual)] (\(result.disposition.rawValue))")
            if !passed {
                print("  expected: \(fixture.expectedName) [\(fixture.expectedQuantity)]")
                print("  explanation: \(result.explanation.joined(separator: "; "))")
                print("  preparation: \(result.omittedPreparation); unmatched: \(result.unmatchedText); grocery: \(String(describing: result.grocery.amount)) \(String(describing: result.grocery.unit))")
                failures += 1
            }
        }

        let paste = parser.parseList("milk, bread, eggs")
        if paste.map(\.displayName) != ["Milk", "Bread", "Eggs"] {
            print("FAIL comma-separated recognized paste list → \(paste.map(\.displayName))")
            failures += 1
        } else { print("PASS comma-separated recognized paste list") }

        for source in ["toaster, chair", "toaster,chair", "toaster,, chair,", "toaster; chair", "toaster\tchair", "toaster\nchair"] {
            let products = ParsedGrocery.productEntries(in: source)
            if products.map(\.name) != ["toaster", "chair"] {
                print("FAIL explicit product-entry separators: \(source) → \(products.map(\.name))")
                failures += 1
            } else { print("PASS explicit product-entry separators: \(source)") }
        }
        let mixedProducts = ParsedGrocery.productEntries(in: "milk, toaster, 2 eggs")
        check(mixedProducts.map(\.name) == ["milk", "toaster", "2 eggs"]
              && mixedProducts.allSatisfy { $0.amount == nil && $0.unit == nil },
              "manual entry preserves known/unknown wording without extracting quantities")
        let lemonProducts = ParsedGrocery.productEntries(in: "lemon, Lemon tree, 2 lemon trees")
        check(lemonProducts.map(\.name) == ["lemon", "Lemon tree", "2 lemon trees"],
              "manual entry keeps distinct product names without dictionary canonicalisation")
        let literalNames = ["500 g penne pasta", "new apples", "Firm tofu thinly sliced", "1/3 cup freshly grated romano", "milk and bread", "orzo", "• Milk", "Brand  BBQ sauce"]
        let literalProducts = ParsedGrocery.productEntries(in: "  " + literalNames.joined(separator: " ; ") + "  ")
        check(literalProducts.map(\.name) == literalNames
              && literalProducts.allSatisfy { $0.amount == nil && $0.unit == nil },
              "manual entry trims edges only, preserving quantities, qualifiers, preparation, aliases and spacing")
        let importedProduct = parser.parseGroceries("500 g penne pasta")
        check(importedProduct.count == 1 && importedProduct.first?.name == "Penne"
              && importedProduct.first?.amount == 500 && importedProduct.first?.unit == "g",
              "imports still canonicalise ingredient names and extract quantities")
        for (spoken, expected) in [
            ("eggs and milk", ["eggs", "milk"]),
            ("Eggs, milk, and bread.", ["Eggs", "milk", "bread"]),
            ("2 litres of milk & 6 eggs", ["2 litres of milk", "6 eggs"]),
            ("brandy snaps", ["brandy snaps"]),
            ("milk?", ["milk"]),
        ] {
            let entries = ParsedGrocery.spokenEntries(in: spoken)
            check(entries.map(\.name) == expected && entries.allSatisfy { $0.amount == nil && $0.unit == nil },
                  "Siri dictation separates products on and/&: \(spoken) → \(entries.map(\.name))")
        }
        check(ParsedGrocery.spokenEntries(in: " and . , ").isEmpty, "Siri dictation ignores empty products")
        if !ParsedGrocery.productEntries(in: " , ;\t\n, ").isEmpty {
            print("FAIL empty product segments must be ignored")
            failures += 1
        } else { print("PASS empty product segments are ignored") }
        if parser.parseGroceries("2 cans beans, drained and rinsed").count != 1 {
            print("FAIL recipe/import preparation comma handling changed")
            failures += 1
        } else { print("PASS recipe/import preparation comma handling preserved") }

        let reminder = parser.parseRecord("2 cans beans, drained and rinsed")
        if reminder?.displayName != "Beans" {
            print("FAIL one Reminder remains one ingredient")
            failures += 1
        } else { print("PASS one Reminder remains one ingredient") }

        if parser.parseRecord("milk and bread")?.disposition != .ambiguous {
            print("FAIL multiple ingredient matches are ambiguous")
            failures += 1
        } else { print("PASS multiple ingredient matches are ambiguous") }

        if [" •  ", "---", "  ", "·"].contains(where: { parser.parseRecord($0) != nil }) {
            print("FAIL blank or bullet-only entries must not create empty groceries")
            failures += 1
        } else { print("PASS blank and bullet-only entries are ignored") }

        // Share-sheet text: one item per line, markers stripped, commas kept.
        let shared = ShareTextParser.items(in: "- [ ] 2L milk\n• eggs\n1. bread, sliced\n☐ cheese\n2) weetbix\n\n- \n•\n", parser: parser)
        check(shared.map(\.name) == ["Milk", "Eggs", "bread, sliced", "Cheese", "weetbix"],
              "share lines strip bullets, checkboxes and numbering: \(shared.map(\.name))")
        check(shared.first?.amount == 2 && shared.first?.unit == "l" && shared.first?.rawLines == ["2L milk"],
              "share lines parse quantities with the import parser")
        check(ShareTextParser.items(in: "beans, drained and rinsed", parser: parser).count == 1,
              "share lines never split on commas")
        let duplicated = ShareTextParser.items(in: "milk\n2L milk\nmilk", parser: parser)
        check(duplicated.count == 1 && duplicated[0].amount == 2 && duplicated[0].rawLines.count == 3,
              "duplicate share lines merge like manual-add staging")
        check(ShareTextParser.entries(fromLines: ["- [x] 500 g penne pasta", " • "], parser: parser).map(\.name) == ["Penne"],
              "ingestion re-parsing strips markers and drops unreadable lines")
        check(ShareTextParser.cleanedLine("3.14 milk") == "3.14 milk",
              "decimal text is not mistaken for list numbering")
        // Real device regression: Paprika vends an NSKeyedArchiver binary
        // plist, which must unarchive to its text instead of splitting the
        // plist bytes themselves into fake items.
        func archivedText(_ object: Any) -> String? {
            guard let data = try? NSKeyedArchiver.archivedData(withRootObject: object, requiringSecureCoding: false) else { return nil }
            return ShareTextDecoding.text(from: data)
        }
        check(archivedText("challah" as NSString) == "challah",
              "archived NSString payload unarchives to its text")
        check(archivedText(NSAttributedString(string: "challah\n2L milk", attributes: [:])) == "challah\n2L milk",
              "archived NSAttributedString payload unarchives to its text")
        check(archivedText(["challah", "eggs"] as NSArray) == "challah\neggs",
              "archived string array payload unarchives one item per line")
        check(ShareTextParser.items(in: archivedText("challah" as NSString) ?? "", parser: parser).map(\.name) == ["challah"],
              "one archived challah share becomes exactly one item")
        check(ShareTextDecoding.text(from: Data("milk\neggs".utf8)) == "milk\neggs",
              "plain UTF-8 data still decodes as text")
        let binaryGarbage = Data([0x62, 0x70, 0x6C, 0x69, 0x73, 0x74, 0x30, 0x30, 0x00, 0x01, 0x02, 0xFF])
        check(ShareTextDecoding.text(from: binaryGarbage) == nil,
              "undecodable binary data yields no text")
        check(ShareTextDecoding.readableText("bplist00'\u{01}garbage") == nil
              && ShareTextParser.items(in: "bplist00'\u{01}garbage\nmore", parser: parser).isEmpty,
              "binary plist bytes shown as text are never parsed as items")
        // Heading lines start unticked: once from attributed formatting
        // (Notes Title/Heading styles), once from the plain-text fallback.
        typealias PStyle = ShareTextDecoding.ParagraphStyle
        let styledLines = ["Weekly shop", "- milk", "Shopping", "- eggs", "bold body"]
        let styledStyles = [PStyle(fontSize: 28), PStyle(fontSize: 12),
                            PStyle(fontSize: 17, isBold: true), PStyle(fontSize: 12),
                            PStyle(fontSize: 12, isBold: true)]
        check(ShareTextDecoding.headingLines(lines: styledLines, styles: styledStyles) == [0, 2],
              "Title and middle Heading styles are headings; bold body text is not")
        check(ShareTextDecoding.headingLines(lines: ["Groceries"], styles: [PStyle(fontSize: 28)]) == [0],
              "a lone large title line is a heading")
        check(ShareTextDecoding.plainTextHeadingLines(in: "Shopping\n\n- milk\n- eggs") == [0]
              && ShareTextDecoding.plainTextHeadingLines(in: "Shopping\n- milk") == [0],
              "plain-text title followed by a blank line or list lines is a heading")
        check(ShareTextDecoding.plainTextHeadingLines(in: "challah").isEmpty
              && ShareTextDecoding.plainTextHeadingLines(in: "milk\neggs").isEmpty
              && ShareTextDecoding.plainTextHeadingLines(in: "- milk\n- eggs").isEmpty,
              "single-line and ordinary first items are never plain-text headings")
        let notedItems = ShareTextParser.items(in: "Weekly shop\n- milk\n- eggs", parser: parser, headingLines: [0])
        check(notedItems.map(\.name) == ["Weekly shop", "Milk", "Eggs"]
              && notedItems.map(\.startsTicked) == [false, true, true],
              "note title starts unticked while list items start ticked")
        let middleHeading = ShareTextParser.items(in: "milk\nWeekly\n- eggs", parser: parser, headingLines: [1])
        check(middleHeading.map(\.startsTicked) == [true, false, true],
              "a heading in the middle starts unticked without affecting neighbours")
        let paprikaItems = ShareTextParser.items(in: archivedText("challah" as NSString) ?? "", parser: parser)
        check(paprikaItems.count == 1 && paprikaItems.first?.startsTicked == true,
              "Paprika archived single-item share stays ticked")
        // OurGroceries-style shared text (fixture): category headings and a
        // crossed-off section, as its email/message share and printed
        // lists group items. Headings and crossed-off items start unticked
        // so only still-needed items are added by default.
        let ourGroceries = ShareTextParser.items(
            in: "Groceries\nDairy\nmilk\ncheese\nProduce:\napples\n- [ ] butter\nCrossed off\nbread\n☑ eggs\n",
            parser: parser)
        check(ourGroceries.map { $0.name.lowercased() } == ["groceries", "dairy", "milk", "cheese", "produce", "apples", "butter", "crossed off", "bread", "eggs"],
              "OurGroceries category and crossed-off lines parse in order: \(ourGroceries.map(\.name))")
        check(ourGroceries.map(\.startsTicked) == [true, false, true, true, false, true, true, false, false, false],
              "category headings, the crossed-off heading, crossed-off items and checked lines start unticked; unchecked lines stay ticked")
        let checkedOnly = ShareTextParser.items(in: "☑ milk\n✓ eggs\n- [x] bread\n☐ cheese\n- [ ] butter\nmilk", parser: parser)
        check(checkedOnly.map(\.startsTicked) == [true, false, false, true, true],
              "checked markers start unticked without dropping the item, and a later unchecked duplicate re-ticks the merged item")
        check(ShareTextParser.isCheckedLine("  - [X] milk") && ShareTextParser.isCheckedLine("☑ milk")
              && !ShareTextParser.isCheckedLine("- [ ] milk") && !ShareTextParser.isCheckedLine("☐ milk")
              && !ShareTextParser.isCheckedLine("milk"),
              "checked-line detection covers bullet checkboxes and rejects unchecked or plain lines")
        let plainList = ShareTextParser.items(in: "milk\neggs\nbread, sliced", parser: parser)
        check(plainList.map(\.startsTicked) == [true, true, true],
              "an ordinary plain list is unaffected by heading detection")
        check(ShareTextDecoding.headingLines(lines: ["milk", "bread"],
              styles: [PStyle(), PStyle(isStruckThrough: true)]) == [1],
              "strikethrough lines (already crossed off in formatted shared text) start unticked")
        check(ShareTextParser.entries(fromLines: ["milk", "butter"], parser: parser).count == 2,
              "ingestion re-parsing is unchanged for lines the person ticked")
        // Destination preference: last share, else last-used Add, else first.
        let destA = ShareImportDestination(id: UUID(), name: "A", rgb: nil)
        let destB = ShareImportDestination(id: UUID(), name: "B", rgb: nil)
        let destC = ShareImportDestination(id: UUID(), name: "C", rgb: nil)
        let allDests = [destA, destB, destC]
        check(ShareImportDestinationChoice.selectedID(destinations: allDests, lastShareListID: destC.id, snapshotPreferredListID: destB.id) == destC.id,
              "last share destination wins over snapshot preference")
        check(ShareImportDestinationChoice.selectedID(destinations: allDests, lastShareListID: UUID(), snapshotPreferredListID: destB.id) == destB.id,
              "snapshot preference wins over first entry when last share is unavailable")
        check(ShareImportDestinationChoice.selectedID(destinations: allDests, lastShareListID: nil, snapshotPreferredListID: nil) == destA.id,
              "first entry is the fallback destination")
        check(ShareImportDestinationChoice.preferredID(lastAddListID: destC.id, availableListIDs: allDests.map(\.id)) == destC.id
              && ShareImportDestinationChoice.preferredID(lastAddListID: nil, availableListIDs: allDests.map(\.id)) == destA.id
              && ShareImportDestinationChoice.preferredID(lastAddListID: UUID(), availableListIDs: allDests.map(\.id)) == destA.id,
              "snapshot preference is last-used Add destination, else first")
        let queueDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareImportQueueTests-\(UUID().uuidString)", isDirectory: true)
        let queue = ShareImportQueue(directory: queueDirectory)
        let first = ShareImportRequest(id: UUID(), createdAt: Date(timeIntervalSince1970: 20),
                                       destinationListID: UUID(), lines: ["milk"])
        let second = ShareImportRequest(id: UUID(), createdAt: Date(timeIntervalSince1970: 10),
                                        destinationListID: UUID(), lines: ["eggs"])
        try queue.enqueue(first)
        try queue.enqueue(second)
        check(queue.pending() == [second, first], "share queue returns requests oldest first")
        try queue.retarget(id: second.id, to: first.destinationListID)
        check(queue.pending().first?.destinationListID == first.destinationListID,
              "share queue retarget rewrites the destination")
        queue.remove(id: first.id)
        check(queue.pending().map(\.id) == [second.id], "share queue removal deletes only its file")
        queue.clearAll()
        check(queue.pending().isEmpty, "share queue clear removes every pending request")
        try? FileManager.default.removeItem(at: queueDirectory)

        // Browser product shares: pure sanitizer, classifier and matcher.
        typealias BrowserParser = ShareBrowserProductParser
        check(BrowserParser.sanitizeURL("https://www.coles.com.au/product/milk-123?utm_source=x&fbclid=y")
              == "https://www.coles.com.au/product/milk-123",
              "tracking query parameters are dropped from a shared product URL")
        check(BrowserParser.sanitizeURL("https://www.amazon.com.au/dp/B012345678/ref=sr_1_1?keywords=milk&qid=9&th=1&psc=1&color_name=Red")
              == "https://www.amazon.com.au/dp/B012345678?th=1&psc=1&color_name=Red",
              "Amazon ref path and search-session parameters drop while variant selections stay")
        check(BrowserParser.sanitizeURL("http://www.bunnings.com.au/example-product_p123456")
              == "https://www.bunnings.com.au/example-product_p123456",
              "http product links upgrade to https")
        check(BrowserParser.sanitizeURL("https://user:pass@www.coles.com.au/product/milk-1") == nil
              && BrowserParser.sanitizeURL("https://www.coles.com.au:8443/product/milk-1") == nil
              && BrowserParser.sanitizeURL("listrunner://lists/abc") == nil
              && BrowserParser.sanitizeURL("https://www.coles.com.au/") == nil,
              "credentialed, odd-port, non-web and homepage URLs are rejected")
        check(BrowserParser.sanitizeURL("https://www.coles.com.au/product/milk-1#reviews")
              == "https://www.coles.com.au/product/milk-1"
              && BrowserParser.sanitizeURL("https://shop.example/p/abc#/product/abc")
              == "https://shop.example/p/abc#/product/abc",
              "tracking fragments drop while SPA route fragments stay")
        let sanitizedOnce = BrowserParser.sanitizeURL("https://www.99bikes.com.au/products/example-bike?variant=42&utm_medium=x")
        check(sanitizedOnce == "https://www.99bikes.com.au/products/example-bike?variant=42"
              && sanitizedOnce.flatMap(BrowserParser.sanitizeURL) == sanitizedOnce,
              "variant query parameters stay and sanitizing is idempotent")
        let urlOnly = BrowserParser.candidate(from: ShareBrowserProductInput(
            text: "", urls: ["https://www.coles.com.au/product/milk-123"]))
        check(urlOnly?.urlString == "https://www.coles.com.au/product/milk-123" && urlOnly?.title == nil,
              "a URL-only share classifies as a browser product with no invented title")
        let titleAndURL = BrowserParser.candidate(from: ShareBrowserProductInput(
            text: "Full Cream Milk 2L | Coles\nhttps://www.coles.com.au/product/milk-123"))
        check(titleAndURL?.title == "Full Cream Milk 2L | Coles"
              && titleAndURL?.urlString == "https://www.coles.com.au/product/milk-123",
              "title-plus-URL text classifies as one browser product")
        let separate = BrowserParser.candidate(from: ShareBrowserProductInput(
            text: "Full Cream Milk 2L",
            urls: ["https://www.coles.com.au/product/milk-123"],
            metadataTitle: "Full Cream Milk 2L | Coles",
            metadataURL: "https://www.coles.com.au/product/milk-123?utm_source=safari"))
        check(separate?.title == "Full Cream Milk 2L | Coles"
              && separate?.urlString == "https://www.coles.com.au/product/milk-123",
              "redundant URL/title/metadata representations collapse to one product")
        let oneLine = BrowserParser.candidate(from: ShareBrowserProductInput(
            text: "Full Cream Milk 2L https://www.coles.com.au/product/milk-123"))
        check(oneLine?.title == "Full Cream Milk 2L" && oneLine?.urlString != nil,
              "a title and URL on one line classify as one product")
        check(BrowserParser.candidate(from: ShareBrowserProductInput(
            text: "milk\neggs\nhttps://www.coles.com.au/product/milk-123")) == nil,
              "a grocery list containing a link stays a plain-text share")
        check(BrowserParser.candidate(from: ShareBrowserProductInput(
            text: "https://www.coles.com.au/product/milk-123",
            urls: ["https://www.woolworths.com.au/shop/productdetails/9"])) == nil,
              "two distinct URLs never collapse into one product")
        check(BrowserParser.candidate(from: ShareBrowserProductInput(
            text: "challah")) == nil,
              "ordinary one-line plain text is not a browser product")
        check(BrowserParser.cleanedTitle("Milk 2L | Coles", host: "www.coles.com.au", matchedStoreName: "Coles") == "Milk 2L"
              && BrowserParser.cleanedTitle("coles.com.au: Milk 2L", host: "coles.com.au", matchedStoreName: nil) == "Milk 2L",
              "page titles drop the matched store suffix and a leading host prefix")
        check(BrowserParser.editableNameFallback(forSanitizedURL: "https://www.bunnings.com.au/example-product_p123456") == "example product"
              && BrowserParser.editableNameFallback(forSanitizedURL: "https://www.amazon.com.au/dp/B012345678") == nil,
              "slug fallback names readable product slugs and nothing for bare ASIN paths")
        check(BrowserParser.sanitizeURL("https://99bikes.com.au/products/met-vinci-mips-helmet-white-2022")
              == "https://99bikes.com.au/products/met-vinci-mips-helmet-white-2022"
              && BrowserParser.editableNameFallback(forSanitizedURL: "https://99bikes.com.au/products/met-vinci-mips-helmet-white-2022")
              == "met vinci mips helmet white 2022",
              "the 99 Bikes sample URL survives sanitizing exactly with a readable slug")
        check(BrowserParser.sanitizeURL("https://www.amazon.com.au/dp/B01CAADVJO")
              == "https://www.amazon.com.au/dp/B01CAADVJO"
              && BrowserParser.editableNameFallback(forSanitizedURL: "https://www.amazon.com.au/dp/B01CAADVJO") == nil
              && BrowserParser.candidate(from: ShareBrowserProductInput(
                    urls: ["https://www.amazon.com.au/dp/B01CAADVJO"]))?.urlString
                  == "https://www.amazon.com.au/dp/B01CAADVJO",
              "the Amazon AU sample URL survives sanitizing exactly with no invented name")
        // Editor handoff boundary (deterministic, no Safari chrome):
        // the URL the editor re-sanitizes before opening is identical,
        // with host, path and ASIN exact.
        let amazonSanitized = BrowserParser.sanitizeURL("https://www.amazon.com.au/dp/B01CAADVJO?utm_source=handoff")
        let amazonURL = amazonSanitized.flatMap(URL.init(string:))
        check(amazonSanitized == "https://www.amazon.com.au/dp/B01CAADVJO"
              && amazonSanitized.flatMap(BrowserParser.sanitizeURL) == amazonSanitized
              && amazonURL?.scheme == "https"
              && amazonURL?.host == "www.amazon.com.au"
              && amazonURL?.path == "/dp/B01CAADVJO"
              && amazonURL?.lastPathComponent == "B01CAADVJO",
              "editor handoff re-sanitizes the saved Amazon AU URL identically (https/host/path/ASIN exact)")
        let knownColes = ShareKnownStore(storeID: "coles", displayName: "Coles",
                                         hosts: ["www.coles.com.au", "coles.com.au"])
        let knownBunnings = ShareKnownStore(storeID: "bunnings", displayName: "Bunnings",
                                            hosts: ["www.bunnings.com.au"])
        let destColes = ShareImportDestination(id: UUID(), name: "Coles", rgb: nil, storeID: "coles")
        let destInbox = ShareImportDestination(id: UUID(), name: "Inbox", rgb: nil)
        check(BrowserParser.knownStore(forHost: "www.coles.com.au", in: [knownBunnings, knownColes])?.storeID == "coles"
              && BrowserParser.knownStore(forHost: "amzn.to", in: [knownColes]) == nil,
              "host matching finds the registered store and leaves short links unknown")
        check(BrowserParser.destination(for: knownColes, in: [destInbox, destColes])?.id == destColes.id
              && BrowserParser.destination(for: knownBunnings, in: [destInbox, destColes]) == nil,
              "a disabled known store has no destination to suggest")
        let offInboxID = UUID()
        let withOffInbox = BrowserParser.effectiveDestinations(
            [destColes], inboxListID: offInboxID, matchedDestinationID: nil)
        check(withOffInbox.count == 2 && withOffInbox.last?.id == offInboxID
              && withOffInbox.last?.name == "Inbox",
              "an unmatched browser product gains an explicit off-Inbox destination")
        check(BrowserParser.effectiveDestinations([destColes], inboxListID: offInboxID,
                                                  matchedDestinationID: destColes.id) == [destColes]
              && BrowserParser.effectiveDestinations([destInbox], inboxListID: destInbox.id,
                                                     matchedDestinationID: nil) == [destInbox]
              && BrowserParser.effectiveDestinations([], inboxListID: nil,
                                                     matchedDestinationID: nil).isEmpty,
              "no off-Inbox entry when matched, already offered, or unknown to the snapshot")
        // Scoped storefront links: the exact context marker survives
        // sanitizing (only tracking params drop), but attribution is
        // closed-world — Fresh only on the exact single almBrandId,
        // never from a bare ASIN, another brand, a conflicting marker
        // set, or the host alone; Instacart retailers stay distinct by
        // their single retailerSlug even for the same product ID.
        let freshURL = "https://www.amazon.com/Dole-Banana-Bunch/dp/B07ZLFPXHC"
            + "?content-id=amzn1.sym.test&fpw=alm&almBrandID=QW1hem9uIEZyZXNo&utm_source=x"
        let freshSanitized = "https://www.amazon.com/Dole-Banana-Bunch/dp/B07ZLFPXHC"
            + "?fpw=alm&almBrandID=QW1hem9uIEZyZXNo"
        let instacartAldi = "https://instacart.com/products/16902710-friendly-farms-whole-milk?retailerSlug=aldi"
        let instacartPublix = "https://instacart.com/products/16902710-friendly-farms-whole-milk?retailerSlug=publix"
        let knownAmazon = ShareKnownStore(storeID: "amazon", displayName: "Amazon US",
                                          hosts: ["www.amazon.com", "amazon.com"])
        let knownInstacart = ShareKnownStore(storeID: "instacart", displayName: "Instacart",
                                             hosts: ["www.instacart.com", "instacart.com"])
        check(BrowserParser.sanitizeURL(freshURL) == freshSanitized
              && BrowserParser.sanitizeURL(freshSanitized) == freshSanitized
              && BrowserParser.sanitizeURL(instacartAldi) == instacartAldi
              && instacartAldi != instacartPublix,
              "Fresh almBrandId and Instacart retailerSlug survive sanitizing idempotently; retailers stay distinct")
        check(BrowserParser.isAmazonFreshScoped(freshSanitized)
              && !BrowserParser.isAmazonFreshScoped("https://www.amazon.com/dp/B07ZLFPXHC")
              && !BrowserParser.isAmazonFreshScoped("https://www.amazon.com/dp/B07ZLFPXHC?almBrandID=VUZHIFdob2xlIEZvb2Rz")
              && !BrowserParser.isAmazonFreshScoped("https://www.amazon.com/dp/B07ZLFPXHC?almBrandID=QW1hem9uIEZyZXNo&almBrandID=VUZHIFdob2xlIEZvb2Rz")
              && !BrowserParser.isAmazonFreshScoped("https://www.amazon.com.au/dp/B07ZLFPXHC?almBrandID=QW1hem9uIEZyZXNo")
              && !BrowserParser.isAmazonFreshScoped("https://www.amazon.com/dp/B07ZLFPXHC?ALMBRANDID=QW1hem9uIEZyZXNo"),
              "Fresh scope requires exactly one exact almBrandID on amazon.com — bare, other-brand, conflicting and foreign-host links never qualify")
        check(BrowserParser.knownStore(forSanitizedURL: freshSanitized,
                                       in: [knownAmazon, knownInstacart]) == nil
              && BrowserParser.knownStore(forSanitizedURL: "https://www.amazon.com/dp/B07ZLFPXHC?almBrandID=VUZHIFdob2xlIEZvb2Rz",
                                          in: [knownAmazon]) == nil
              && BrowserParser.knownStore(forSanitizedURL: "https://www.amazon.com/dp/B07ZLFPXHC",
                                          in: [knownAmazon])?.storeID == "amazon"
              && BrowserParser.knownStore(forSanitizedURL: instacartAldi,
                                          in: [knownAmazon, knownInstacart])?.storeID == "instacart",
              "scoped Amazon brand links match no generic store; bare Amazon and Instacart links keep host matching")
        check(BrowserParser.instacartRetailerSlug(inSanitizedURL: instacartAldi) == "aldi"
              && BrowserParser.instacartRetailerSlug(inSanitizedURL: instacartPublix) == "publix"
              && BrowserParser.instacartRetailerSlug(inSanitizedURL: "https://instacart.com/products/16902710-x") == nil
              && BrowserParser.instacartRetailerSlug(inSanitizedURL: "https://instacart.com/products/16902710-x?retailerSlug=aldi&retailerSlug=publix") == nil
              && BrowserParser.instacartRetailerSlug(inSanitizedURL: "https://instacart.com/products/16902710-x?retailerSlug=") == nil
              && BrowserParser.instacartRetailerSlug(inSanitizedURL: "https://www.amazon.com/products/16902710-x?retailerSlug=aldi") == nil,
              "Instacart retailer needs exactly one valid retailerSlug on instacart.com")
        check(BrowserParser.prefersInboxFallback(forSanitizedURL: freshSanitized, matchedDestinationID: nil)
              && BrowserParser.prefersInboxFallback(forSanitizedURL: instacartAldi, matchedDestinationID: nil)
              && !BrowserParser.prefersInboxFallback(forSanitizedURL: freshSanitized, matchedDestinationID: destColes.id)
              && !BrowserParser.prefersInboxFallback(forSanitizedURL: "https://www.amazon.com/dp/B07ZLFPXHC", matchedDestinationID: nil)
              && !BrowserParser.prefersInboxFallback(forSanitizedURL: "https://instacart.com/store/aldi/s?k=milk", matchedDestinationID: nil),
              "scoped Fresh/Instacart products prefer the explicit Inbox fallback over guessing a list")
        check(BrowserParser.scopedContextBlocksGenericOrigin(forSanitizedURL: freshSanitized)
              && BrowserParser.scopedContextBlocksGenericOrigin(forSanitizedURL: "https://instacart.com/products/16902710-x")
              && !BrowserParser.scopedContextBlocksGenericOrigin(forSanitizedURL: instacartAldi)
              && !BrowserParser.scopedContextBlocksGenericOrigin(forSanitizedURL: "https://www.amazon.com/dp/B07ZLFPXHC"),
              "origin is blocked for brand-scoped Amazon and slug-less Instacart products only")
        check(ShareImportDestinationChoice.allowsIngestion(
                destinationListID: destColes.id, availableListIDs: [destColes.id],
                inboxListID: offInboxID, isBrowserProduct: false)
              && ShareImportDestinationChoice.allowsIngestion(
                destinationListID: offInboxID, availableListIDs: [destColes.id],
                inboxListID: offInboxID, isBrowserProduct: true)
              && !ShareImportDestinationChoice.allowsIngestion(
                destinationListID: offInboxID, availableListIDs: [destColes.id],
                inboxListID: offInboxID, isBrowserProduct: false)
              && !ShareImportDestinationChoice.allowsIngestion(
                destinationListID: destColes.id, availableListIDs: [],
                inboxListID: offInboxID, isBrowserProduct: true),
              "only browser products may ingest into an off Inbox; everything else needs an available list")
        // Queue compatibility: older files without browserProduct decode,
        // browser files round-trip, and retargeting preserves the product.
        let legacyJSON = """
        {"id":"60000000-0000-4000-8000-000000000010","createdAt":"2026-12-01T00:00:00Z","destinationListID":"60000000-0000-4000-8000-000000000011","lines":["milk"]}
        """
        let legacyDecoder = JSONDecoder(); legacyDecoder.dateDecodingStrategy = .iso8601
        let legacyRequest = try? legacyDecoder.decode(
            ShareImportRequest.self, from: Data(legacyJSON.utf8))
        check(legacyRequest?.lines == ["milk"] && legacyRequest?.browserProduct == nil,
              "an older queued share file still decodes as a plain-text request")
        let browserQueue = ShareImportQueue(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareBrowserQueueTests-\(UUID().uuidString)", isDirectory: true))
        let browserRequest = ShareImportRequest(
            id: UUID(), createdAt: Date(timeIntervalSince1970: 30),
            destinationListID: destColes.id, lines: ["Milk 2L"],
            browserProduct: SharedBrowserProduct(name: "Milk 2L", url: "https://www.coles.com.au/product/milk-123",
                                                 sourceStoreID: "coles", quantity: 2))
        try browserQueue.enqueue(browserRequest)
        check(browserQueue.pending() == [browserRequest],
              "a browser product request round-trips through the queue file")
        try browserQueue.retarget(id: browserRequest.id, to: destInbox.id)
        check(browserQueue.pending().first?.browserProduct == browserRequest.browserProduct
              && browserQueue.pending().first?.destinationListID == destInbox.id,
              "retargeting preserves the browser product payload")
        browserQueue.clearAll()

        // Every bundled name/alias must
        // resolve to that ingredient, not merely survive the unknown-name fallback.
        var aliasChecks = 0
        for entry in dictionary.ingredients {
            for term in [entry.name] + entry.aliases {
                aliasChecks += 1
                let result = parser.parseRecord("500 g " + term)
                if result?.ingredientID != entry.id || result?.displayName.isEmpty != false
                    || result.map({ quantityDescription($0.quantity) }) != "measure:500:g" {
                    print("FAIL ingredient alias \(term) should resolve to \(entry.name) with 500 g")
                    failures += 1
                }
                let qualified = parser.parseRecord("500 g special-brand " + term)
                check(qualified?.displayName == "special-brand " + term && qualified?.grocery.amount == 500,
                      "unknown brand/qualifier preserved for \(term)")
            }
        }
        if failures == 0 { print("PASS all \(aliasChecks) ingredient name/alias identity and quantity checks") }

        if failures > 0 { exit(1) }
        print("All \(fixtures.count) parser fixtures, \(aliasChecks) dictionary aliases and focused parser regressions passed.")
    }

    private static func quantityDescription(_ quantity: GroceryQuantity) -> String {
        switch quantity {
        case .unspecified: return "unspecified"
        case .count(let amount): return "count:\(amount.description)"
        case .measure(let amount, let unit): return "measure:\(amount?.description ?? "unspecified"):\(unit)"
        case .packages(let count, let size, let sizeUnit, let container):
            return "packages:\(count?.description ?? "unspecified"):\(size?.description ?? "unspecified"):\(sizeUnit ?? "unspecified"):\(container ?? "unspecified")"
        }
    }
}
