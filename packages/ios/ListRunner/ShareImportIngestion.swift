import Foundation
import SwiftData

// App-side ingestion of one queued share. Parsing reuses IngredientParser
// (the Paprika import parser); staging reuses ShoppingLists.stageAdd, the
// manual-add path with its destination-local duplicate merging. Pending
// status and addition-recency promotion are stageAdd's own behaviour.
enum ShareImportIngestion {
    @MainActor
    static func ingest(entries: [ParsedGrocery], to owner: ListOwner,
                       allItems: [GroceryItem], context: ModelContext) -> [GroceryItem] {
        ShoppingLists.stageAdd(entries, to: owner, allItems: allItems,
                               context: context, insertion: .end)
    }

    @MainActor
    static func ingest(request: ShareImportRequest, to owner: ListOwner,
                       allItems: [GroceryItem], context: ModelContext,
                       parser: IngredientParser = .application) -> [GroceryItem] {
        ingest(entries: ShareTextParser.entries(fromLines: request.lines, parser: parser),
               to: owner, allItems: allItems, context: context)
    }
}
