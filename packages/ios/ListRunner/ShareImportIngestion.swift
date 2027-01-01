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
                       parser: IngredientParser = .application,
                       definition: StoreDefinition? = nil) -> [GroceryItem] {
        if let product = request.browserProduct,
           let promoted = ingestBrowserProduct(product, to: owner, allItems: allItems,
                                                context: context, definition: definition) {
            return promoted
        }
        return ingest(entries: ShareTextParser.entries(fromLines: request.lines, parser: parser),
                      to: owner, allItems: allItems, context: context)
    }

    /// Browser-shared product ingestion. The queued copy is a suggestion
    /// only: the URL is re-sanitized here, the name is taken literally
    /// (never ingredient-parsed), and an origin store is recorded only
    /// when the destination really is the store the URL belongs to —
    /// the store definition must allow the exact URL. Any mismatch
    /// (retargeted to another list, store since disabled or its hosts
    /// changed, unknown site) keeps the sanitized link on a plain item
    /// with no origin. Returns nil when the queued product is unusable,
    /// leaving the caller to fall back to the plain-text lines.
    @MainActor
    static func ingestBrowserProduct(_ product: SharedBrowserProduct, to owner: ListOwner,
                                     allItems: [GroceryItem], context: ModelContext,
                                     definition: StoreDefinition?) -> [GroceryItem]? {
        let name = product.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 512,
              let sanitized = ShareBrowserProductParser.sanitizeURL(product.url),
              let url = URL(string: sanitized) else { return nil }
        let quantity = min(max(product.quantity ?? 1, 1), 999)
        var originStoreID: String?
        if let store = owner.store, product.sourceStoreID == store.rawValue,
           let definition, definition.id == store, definition.allows(url),
           !ShareBrowserProductParser.scopedContextBlocksGenericOrigin(forSanitizedURL: sanitized) {
            originStoreID = store.rawValue
        }
        return ShoppingLists.stageAddBrowserProduct(
            name: name, quantity: quantity, productURL: sanitized,
            originStoreID: originStoreID, to: owner, allItems: allItems, context: context)
    }
}
