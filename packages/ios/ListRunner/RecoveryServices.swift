import Combine
import Foundation
import SwiftData
import WebKit

@MainActor
final class LocalDataController: ObservableObject {
    @Published private(set) var container: ModelContainer?
    @Published private(set) var opening = false
    @Published private(set) var waitingForLock = false
    private let configuration: ModelConfiguration
    private let sharedStorage: Result<SharedShoppingStore, Error>?
    private let legacyStoreURL: URL?
    private var handledWidgetWrite: Data?
    @Published private(set) var syncCoordinator: CloudSyncCoordinator?
    let defaults: UserDefaults
    private let opener: (ModelConfiguration) throws -> ModelContainer
    let diagnostics: DiagnosticStore

    private static var appController: LocalDataController?

    // One controller per process: the app scene and Siri intents share the
    // same container, so a voice add appears in the open list at once.
    static func forApp() -> LocalDataController {
        if let appController { return appController }
        let controller = makeForApp()
        appController = controller
        return controller
    }

    private static func makeForApp() -> LocalDataController {
        #if LISTRUNNER_SHARING_TEST
        // Sharing-test variant: always this app's own persistent,
        // app-private store (separate bundle ID, no App Group entitlement),
        // on every launch including cold launches from a share link. The
        // canonical App Group store is never opened, so real lists cannot
        // sync or migrate from the test app. Deleting the test app deletes
        // this store; the sync sidecar lives beside it (see syncSidecarURL).
        let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = supportDirectory.appendingPathComponent("ListRunnerSharingTest", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return LocalDataController(configuration: ModelConfiguration(schema: ShoppingLists.schema, url: directory.appendingPathComponent("shopping.store"), cloudKitDatabase: .none),
                                   diagnostics: DiagnosticStore(fileURL: directory.appendingPathComponent("diagnostics.json")), defaults: .standard)
        #endif
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["LISTRUNNER_UI_TEST_SESSION"], let token = UUID(uuidString: raw) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ListRunnerUITests/" + token.uuidString)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let defaults = UserDefaults(suiteName: "ListRunnerUITests." + token.uuidString)!
            let navigationFixture = ProcessInfo.processInfo.environment["LISTRUNNER_NAVIGATION_TEST_FIXTURE"]
            if let navigationFixture, ["single", "recovery", "header"].contains(navigationFixture),
               defaults.array(forKey: "knownStoreIDs.v1") == nil {
                defaults.set(StoreID.allCases.map(\.rawValue), forKey: "knownStoreIDs.v1")
                defaults.set(navigationFixture == "header" ? [StoreID.coles.rawValue, StoreID.woolworths.rawValue]
                             : [StoreID.coles.rawValue], forKey: "visibleStoreIDs.v1")
                defaults.set(true, forKey: "storeSetupCompleted.v1")
                defaults.set(StoreID.coles.rawValue, forKey: "activeStoreID")
                // Exercise an older install that last viewed the redundant overview.
                defaults.set(navigationFixture != "header", forKey: "allItemsScope.v1")
            }
            // The state the first-store welcome flow leaves behind (Coles, Bunnings
            // and Woolworths enabled), without ~45 s of UI setup per test.
            if navigationFixture == "stores", defaults.array(forKey: "knownStoreIDs.v1") == nil {
                defaults.set(StoreID.allCases.map(\.rawValue), forKey: "knownStoreIDs.v1")
                defaults.set([StoreID.coles.rawValue, StoreID.bunnings.rawValue, StoreID.woolworths.rawValue],
                             forKey: "visibleStoreIDs.v1")
                defaults.set(true, forKey: "storeSetupCompleted.v1")
                defaults.set(StoreID.bunnings.rawValue, forKey: "activeStoreID")
                defaults.set(false, forKey: "allItemsScope.v1")
            }
            let controller = LocalDataController(configuration: ModelConfiguration(schema: ShoppingLists.schema, url: directory.appendingPathComponent("test.store"), cloudKitDatabase: .none),
                                                 diagnostics: DiagnosticStore(fileURL: directory.appendingPathComponent("diagnostics.json")), defaults: defaults)
            // Fixture shares for UI tests: the same JSON files the share
            // extension writes, seeded into this session's queue directory.
            // "paprika" mimics a Paprika plain-text grocery share; "notes"
            // keeps common list markers for the app-side re-parse to strip.
            if let fixture = ProcessInfo.processInfo.environment["LISTRUNNER_SHARE_IMPORT_FIXTURE"],
               ["paprika", "notes", "browser", "browseroffinbox"].contains(fixture) {
                let base = Date(timeIntervalSince1970: 1_700_000_000)
                let lines: [String] = fixture == "paprika"
                    ? ["2L milk", "weetbix", "Hoisin Sauce"]
                    : fixture.hasPrefix("browser")
                        ? [fixture == "browser" ? "ShareBrowser Milk 2L" : "OffInbox Amazon Sample"]
                        : ["- [ ] 2L milk", "• eggs", "500 g penne pasta"]
                // The browser fixture carries an explicit tracking
                // parameter so tests prove ingestion stores the sanitized
                // URL, never the queued string verbatim. The off-Inbox
                // fixture queues an Amazon AU product to the (off) Inbox
                // list, as the extension's explicit fallback choice does.
                let product: SharedBrowserProduct? = fixture == "browser"
                    ? SharedBrowserProduct(
                        name: "ShareBrowser Milk 2L",
                        url: "https://www.coles.com.au/product/sharebrowser-milk-1234567?utm_source=fixture",
                        sourceStoreID: StoreID.coles.rawValue, quantity: 1)
                    : fixture == "browseroffinbox"
                        ? SharedBrowserProduct(
                            name: "OffInbox Amazon Sample",
                            url: "https://www.amazon.com.au/dp/B01CAADVJO",
                            // Runtime discovery: nil until #43 registers
                            // Amazon AU; destination here is Inbox either
                            // way, so ingestion behavior is unchanged.
                            sourceStoreID: StoreID(rawValue: "amazonAU")?.rawValue, quantity: 1)
                        : nil
                let fixtureID = fixture == "paprika"
                    ? "60000000-0000-4000-8000-000000000001"
                    : fixture == "browser"
                        ? "60000000-0000-4000-8000-000000000003"
                        : fixture == "browseroffinbox"
                            ? "60000000-0000-4000-8000-000000000004"
                            : "60000000-0000-4000-8000-000000000002"
                try? controller.shareQueue.enqueue(ShareImportRequest(
                    id: UUID(uuidString: fixtureID)!,
                    createdAt: base,
                    destinationListID: fixture == "browseroffinbox" ? ListOwner.inboxListID : StoreID.coles.listID,
                    lines: lines, browserProduct: product))
            }
            // Fake shared-list acceptance for UI tests (step 4): publishes
            // one pending "Sam shared Woolworths" choice without iCloud.
            if ProcessInfo.processInfo.environment["LISTRUNNER_FAKE_SHARE_ACCEPTANCE"] == "1" {
                controller.syncCoordinator?.injectFakeAcceptanceForTesting()
            }
            if ProcessInfo.processInfo.environment["LISTRUNNER_FAKE_SHARED_LIST"] == "1" {
                controller.syncCoordinator?.injectFakeOwnSharedListForTesting()
            }
            if ProcessInfo.processInfo.environment["LISTRUNNER_UI_TEST_EMPTY_LIST"] != "1",
               let context = controller.container?.mainContext,
               (try? context.fetchCount(FetchDescriptor<GroceryItem>())) == 0 {
                context.insert(GroceryItem(name: "Coles fixture item", amount: 2, position: 0, listID: StoreID.coles.listID))
                if ProcessInfo.processInfo.environment["LISTRUNNER_UI_TEST_AISLE_ITEMS"] == "1" {
                    for (offset, name) in ["milk", "apples", "bread", "eggs"].enumerated() {
                        context.insert(GroceryItem(name: name, amount: 1, position: offset + 1, listID: StoreID.coles.listID))
                    }
                }
                if navigationFixture == nil || navigationFixture == "header" || navigationFixture == "stores" {
                    context.insert(GroceryItem(name: "Woolworths fixture item", amount: 1, position: 0, listID: StoreID.woolworths.listID))
                }
                if navigationFixture == nil || navigationFixture == "stores" {
                    let tools = ProcessInfo.processInfo.environment["LISTRUNNER_UI_TEST_BUNNINGS_TOOLS"] == "1"
                        ? ["Tool one", "Tool two", "Tool three"] : []
                    for (position, name) in tools.enumerated() {
                        context.insert(GroceryItem(name: name, amount: 1, position: position, listID: StoreID.bunnings.listID))
                    }
                    context.insert(GroceryItem(name: "Bunnings fixture item", amount: 1, position: tools.count, listID: StoreID.bunnings.listID))
                }
                if ProcessInfo.processInfo.environment["LISTRUNNER_ALL_ITEMS_RECOVERY_TEST_FIXTURE"] == "1"
                    || navigationFixture == "recovery" {
                    context.insert(GroceryItem(name: "Unavailable saved item", amount: 1, position: 0, listID: StoreID.tesco.listID))
                    context.insert(GroceryItem(name: "Uncategorised saved item", amount: 1, position: 0,
                                               listID: UUID(uuidString: "00000000-0000-0000-0000-000000000099")!))
                }
                try? context.save()
            }
            // Preload-promotion tests seed their two pending Coles items:
            // typing them under simulator load scrambles or loses text
            // nondeterministically, which made the promotion assert
            // unreachable. Deterministic names keep the exact-row
            // assertions in the test at full strength.
            if ProcessInfo.processInfo.environment["LISTRUNNER_PRELOAD_TEST_FIXTURE"] == "enabled",
               navigationFixture == nil,
               let context = controller.container?.mainContext,
               (try? context.fetchCount(FetchDescriptor<GroceryItem>())) == 0 {
                context.insert(GroceryItem(name: "Apples", amount: 1, position: 0, listID: StoreID.coles.listID))
                context.insert(GroceryItem(name: "Pears", amount: 1, position: 1, listID: StoreID.coles.listID))
                try? context.save()
            }
            return controller
        }
        #endif
        let controller = LocalDataController(sharedStorage: Result { try SharedShoppingStore.application() })
        #if DEBUG
        // Explicit, one-launch developer action. Never reset grocery data,
        // retailer sessions, Reminders permissions or Apple reminders.
        if ProcessInfo.processInfo.arguments.contains("--reset-import-setup") {
            GroceryImportSource.resetSetup(in: controller.defaults)
        }
        // Explicit developer preview reset: only this single onboarding flag.
        // Never persist this argument in the shared scheme.
        if ProcessInfo.processInfo.arguments.contains("--reset-card-collapse-hint") {
            controller.defaults.removeObject(forKey: "hasCollapsedShoppingCards.v1")
        }
        // Share-proof launches only (ShareOpenButtonTests): set the
        // visible stores exactly (empty string = none) so the real App
        // Group destination snapshot the extension reads offers
        // precisely those destinations, without driving the Manage
        // Stores region flow in tests. Never saved in the scheme.
        if let raw = ProcessInfo.processInfo.environment["LISTRUNNER_SHARE_PROOF_SET_STORES"] {
            let requested = raw.split(separator: ",").map(String.init)
                .compactMap(StoreID.init(rawValue:))
            if raw.isEmpty || !requested.isEmpty {
                controller.defaults.set(requested.map(\.rawValue), forKey: "visibleStoreIDs.v1")
                controller.defaults.set(StoreID.allCases.map(\.rawValue), forKey: "knownStoreIDs.v1")
                controller.defaults.set(true, forKey: "storeSetupCompleted.v1")
                // Runtime discovery: absent stores were already dropped
                // by the raw-value lookup above, so this compiles and
                // behaves identically with or without #43's stores.
                let amazonRequested = requested.first { $0.brandID == StoreID.amazon.rawValue }
                if let amazonRequested {
                    var choices = controller.defaults.dictionary(forKey: "storeRegionalChoices.v1") as? [String: String] ?? [:]
                    choices[amazonRequested.brandID] = amazonRequested.rawValue
                    controller.defaults.set(choices, forKey: "storeRegionalChoices.v1")
                }
            }
        }
        #endif
        return controller
    }

    init(configuration: ModelConfiguration = ModelConfiguration(schema: ShoppingLists.schema, cloudKitDatabase: .none),
         diagnostics: DiagnosticStore = DiagnosticStore(), defaults: UserDefaults = .standard,
         sharedStorage: Result<SharedShoppingStore, Error>? = nil,
         legacyStoreURL: URL? = nil,
         opener: @escaping (ModelConfiguration) throws -> ModelContainer = {
             try ShoppingLists.open(configuration: $0)
         }) {
        self.configuration = configuration
        self.diagnostics = diagnostics
        self.defaults = defaults
        self.sharedStorage = sharedStorage
        self.legacyStoreURL = legacyStoreURL
        self.opener = opener
        open()
    }

    func open() {
        guard !opening, container == nil else { return }
        opening = true
        waitingForLock = false
        defer { opening = false }
        do {
            let legacySelectedID = defaults.string(forKey: "lastOverlaySelectedItemID").flatMap(UUID.init(uuidString:))
            if let shared = try sharedStorage?.get() {
                let value = try shared.prepare(legacyURL: legacyStoreURL ?? SharedShoppingStore.privateStoreURL,
                                               legacySelectedID: legacySelectedID)
                // Do not acknowledge a stamp acquired independently from the
                // connection. The first active refresh reads both together.
                container = value.container
                startSyncCoordinator()
                #if os(iOS)
                // An installed widget may have cached an unavailable snapshot
                // before the app published the schema, even if its lists stayed the same.
                if value.publishedSchema { WidgetRefresh.listsChanged() }
                #endif
                return
            }
            let value = try opener(configuration)
            value.mainContext.autosaveEnabled = false
            do {
                try ShoppingLists.prepare(value.mainContext, legacySelectedID: legacySelectedID)
            } catch {
                value.mainContext.rollback()
                throw error
            }
            container = value
            startSyncCoordinator()
        } catch SharedShoppingStoreError.busy {
            container = nil
            waitingForLock = true
        } catch {
            container = nil
            diagnostics.record(.storage, .localOpen, reason: .storageFailure, outcome: .failed)
        }
    }

    /// The sync sidecar lives next to the store: the App Group root
    /// normally, or beside an isolated test/fallback store.
    var syncSidecarURL: URL {
        if let shared = try? sharedStorage?.get() { return shared.syncSidecarURL }
        return configuration.url.deletingLastPathComponent()
            .appendingPathComponent("SyncSidecar.json")
    }

    private func startSyncCoordinator() {
        guard SyncFeature.available, let container else { return }
        if syncCoordinator == nil {
            syncCoordinator = CloudSyncCoordinator(
                modelContainer: container, defaults: defaults,
                sidecarStore: SyncSidecarStore(fileURL: syncSidecarURL))
        }
        syncCoordinator?.startIfEnabled()
    }

    /// Called when the Settings iCloud toggle changes.
    func refreshSync() {
        if SyncFeature.isOn(in: defaults) {
            startSyncCoordinator()
        } else {
            syncCoordinator?.stop()
        }
    }

    func save(_ context: ModelContext) throws {
        guard let shared = try sharedStorage?.get() else {
            try context.save()
            syncCoordinator?.scheduleSend()
            return
        }
        let affectsWidgets = context.insertedModelsArray.contains { $0 is GroceryItem || $0 is GroceryMembership }
            || context.changedModelsArray.contains { $0 is GroceryItem || $0 is GroceryMembership }
            || context.deletedModelsArray.contains { $0 is GroceryItem || $0 is GroceryMembership }
        try shared.withLock(wait: .milliseconds(750)) {
            let newest = try shared.widgetWriteStamp()
            if newest != handledWidgetWrite {
                try shared.mergeWidgetChanges(into: context)
            }
            try context.save()
            handledWidgetWrite = newest
        }
        #if os(iOS)
        if affectsWidgets { WidgetRefresh.listsChanged() }
        #endif
        syncCoordinator?.scheduleSend()
    }

    /// Share-extension handoff lives next to the store: the App Group queue
    /// normally, or a sibling directory for isolated test/fallback stores.
    var shareQueue: ShareImportQueue {
        if let shared = try? sharedStorage?.get() { return shared.shareQueue }
        return ShareImportQueue(directory: configuration.url.deletingLastPathComponent()
            .appendingPathComponent("ShareQueue", isDirectory: true))
    }

    func publishShareDestinations(_ snapshot: ShareImportSnapshot) {
        do {
            guard let shared = try sharedStorage?.get(), try shared.publishShareDestinations(snapshot) else { return }
        } catch {
            diagnostics.record(.storage, .localOpen, reason: .storageFailure, outcome: .failed)
        }
    }

    private static let ingestedShareImportKey = "shareImportIngestedIDs.v1"

    func hasIngestedShareImport(_ id: UUID) -> Bool {
        (defaults.stringArray(forKey: Self.ingestedShareImportKey) ?? []).contains(id.uuidString)
    }

    func recordShareImportIngested(_ id: UUID) {
        var ids = defaults.stringArray(forKey: Self.ingestedShareImportKey) ?? []
        if !ids.contains(id.uuidString) { ids.append(id.uuidString) }
        defaults.set(ids, forKey: Self.ingestedShareImportKey)
    }

    func publishWidgetLists(_ lists: [WidgetListDescriptor]) {
        do {
            guard let shared = try sharedStorage?.get(), try shared.publishWidgetLists(lists) else { return }
            #if os(iOS)
            WidgetRefresh.listsChanged()
            #endif
        } catch {
            diagnostics.record(.storage, .localOpen, reason: .storageFailure, outcome: .failed)
        }
    }

    func refreshWidgetChanges() throws {
        guard let shared = try sharedStorage?.get(), let context = container?.mainContext,
              !context.hasChanges else { return }
        try shared.withLock {
            let newest = try shared.widgetWriteStamp()
            guard newest != handledWidgetWrite else { return }
            // Sheets and selection providers already hold models from this
            // context; replace only their changed fields, not their context.
            do {
                try shared.mergeWidgetChanges(into: context)
                if context.hasChanges { try context.save() }
                handledWidgetWrite = newest
            } catch {
                context.rollback()
                throw error
            }
        }
    }

    func takeWidgetReminderWritebacks(using reminders: PaprikaReminders) throws -> [ReminderWriteback] {
        guard let shared = try sharedStorage?.get(), let context = container?.mainContext,
              !context.hasChanges else { return [] }
        let remove = defaults.object(forKey: GroceryImportSource.removeRemindersKey) as? Bool ?? true
        return try shared.withLock {
            do {
                // A tick can land after the preceding refresh. Merge it into
                // the retained context before handing off the latest revision.
                let newest = try shared.widgetWriteStamp()
                if newest != handledWidgetWrite { try shared.mergeWidgetChanges(into: context) }
                let pending = try context.fetch(FetchDescriptor<GroceryItem>()).filter { $0.widgetReminderWritePending == true }
                let values = remove ? [] : pending.compactMap { reminders.desiredWriteback(for: $0) }
                for item in pending { item.widgetReminderWritePending = nil }
                if context.hasChanges { try context.save() }
                handledWidgetWrite = newest
                return values
            } catch {
                context.rollback()
                throw error
            }
        }
    }

    func resetAfterConfirmation(deleteCloudData: Bool = false) {
        // Offered only when storage cannot open. Never delete an open database,
        // a parent directory, or any WebKit/Reminders storage.
        guard container == nil, !opening, !waitingForLock else { return }
        if deleteCloudData, SyncFeature.available {
            // Step 6: delete this person's own CloudKit copies (never
            // anyone else's shared data) before the sidecar is cleared.
            let zones = CloudSyncCoordinator.ownCloudZoneIDs(
                sidecarStore: SyncSidecarStore(fileURL: syncSidecarURL))
            Task.detached(priority: .utility) {
                await CloudSyncCoordinator.deleteCloudZones(zones)
            }
        }
        do {
            if let shared = try sharedStorage?.get() {
                try shared.resetAfterConfirmation()
                handledWidgetWrite = nil
            } else {
                let url = configuration.url
                for path in [url, URL(fileURLWithPath: url.path + "-wal"), URL(fileURLWithPath: url.path + "-shm")] {
                    if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
                }
                shareQueue.clearAll()
            }
            UserDefaults(suiteName: SharedShoppingStore.groupID)?.removeObject(forKey: "shareImportLastDestination.v1")
            for key in ["lastOverlaySelectedItemID", "lastActiveLocalDate", "activeStoreID",
                        "visibleStoreIDs.v1", "knownStoreIDs.v1", "storeSortMode.v1", "storeSetupCompleted.v1",
                        StoreVisibilityPreferences.inboxEnabledKey,
                         "shoppingCountry.v1", "shoppingCountryInitialized.v1", "storeRegionalChoices.v1", "useLocalIngredientNames.v1",
                         "selectEnabledStoreAfterEmpty.v1", "pendingEnabledStoreSelection.v1",
                         GroceryImportSource.preferenceKey, GroceryImportSource.removeRemindersKey,
                         GroceryImportSource.remindersListIDKey, GroceryImportSource.remindersListNameKey,
                          "autoScrollToResults.v1", "appearance.v1", "hasCollapsedShoppingCards.v1", "allItemsScope.v1", "allItemsGrouping.v1",
                          "allItemsRecentStoreOrder.v1", "allItemsRecentItemOrder.v1", "allItemsAddDestination.v1", "allItemsDraft.v1",
                          "siriDefaultList.v1", "shareLastAddDestination.v1", Self.ingestedShareImportKey,
                           ItemEntryHistory.storageKey,
                          SyncFeature.preferenceKey, "icloudSyncDeviceID.v1"] {
                defaults.removeObject(forKey: key)
            }
            // Per-list aisle arrangement keys embed a list ID, so sweep by prefix.
            for key in defaults.dictionaryRepresentation().keys
                where key.hasPrefix(ItemAisleOrder.modeKeyPrefix) || key.hasPrefix(ItemAisleOrder.orderKeyPrefix) {
                defaults.removeObject(forKey: key)
            }
            try diagnostics.clear()
            syncCoordinator = nil
            SyncSidecarStore(fileURL: syncSidecarURL).clear()
            open()
        } catch {
            diagnostics.record(.storage, .localReset, reason: .storageFailure, outcome: .failed)
        }
    }
}

enum StoreWebsiteData {
    @MainActor
    static func clear(in store: WKWebsiteDataStore, for storeID: StoreID) async -> Bool {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types).filter { storeID.ownsDataDomain($0.displayName) }
        await store.removeData(ofTypes: types, for: records)
        let cookies = await store.httpCookieStore.allCookies()
        for cookie in cookies where storeID.ownsDataDomain(cookie.domain) {
            await store.httpCookieStore.deleteCookie(cookie)
        }
        let remainingRecords = await store.dataRecords(ofTypes: types).filter { storeID.ownsDataDomain($0.displayName) }
        let remainingCookies = await store.httpCookieStore.allCookies().filter { storeID.ownsDataDomain($0.domain) }
        return remainingRecords.isEmpty && remainingCookies.isEmpty
    }
}
