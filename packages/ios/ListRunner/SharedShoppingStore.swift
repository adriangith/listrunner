import Darwin
import Foundation
import SQLite3
import SwiftData

enum SharedShoppingStoreError: Error {
    case appGroupUnavailable, notPrepared, busy, invalidSQLiteStore, migrationVerificationFailed
}

/// The containing app alone prepares the canonical store. App and extension
/// coordinate saves through the same lock, outside of SQLite's own locking.
struct SharedShoppingStore {
    static let groupID = "group.com.adrianzafir.listrunner"

    let root: URL
    private var liveDirectory: URL { root.appendingPathComponent("Current", isDirectory: true) }
    private var stageDirectory: URL { root.appendingPathComponent("Staging", isDirectory: true) }
    private var abandonedLegacy: URL { root.appendingPathComponent("IgnoreLegacy") }
    private var writeStamp: URL { root.appendingPathComponent("WidgetWrite") }
    var storeURL: URL { liveDirectory.appendingPathComponent("shopping.store") }
    var shareQueue: ShareImportQueue { ShareImportQueue(directory: root.appendingPathComponent("ShareQueue", isDirectory: true)) }
    var shareDestinationsURL: URL { root.appendingPathComponent("ShareDestinations.json") }
    var syncSidecarURL: URL { root.appendingPathComponent("SyncSidecar.json") }
    private let schemaMarkerName = "ShoppingSchema"
    private var schemaMarkerURL: URL { liveDirectory.appendingPathComponent(schemaMarkerName) }
    private var schemaMarker: Data { Data(String(describing: ShoppingLists.currentSchema.versionIdentifier).utf8) }

    static func application() throws -> Self {
        guard let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            throw SharedShoppingStoreError.appGroupUnavailable
        }
        return Self(root: directory.appendingPathComponent("ListRunner", isDirectory: true))
    }

    static var privateStoreURL: URL {
        ModelConfiguration(schema: ShoppingLists.schema, groupContainer: .none, cloudKitDatabase: .none).url
    }

    private func configuration(at url: URL, readOnly: Bool = false) -> ModelConfiguration {
        ModelConfiguration(schema: ShoppingLists.schema, url: url, allowsSave: !readOnly, cloudKitDatabase: .none)
    }

    @MainActor
    func prepare(legacyURL: URL, legacySelectedID: UUID?,
                 beforePublish: () throws -> Void = {}) throws -> (container: ModelContainer, publishedSchema: Bool) {
        try withLock(wait: .seconds(1)) {
            let fm = FileManager.default
            let hadSchema = (try? Data(contentsOf: schemaMarkerURL)) == schemaMarker
            if !fm.fileExists(atPath: liveDirectory.path) {
                if fm.fileExists(atPath: stageDirectory.path) { try fm.removeItem(at: stageDirectory) }
                try fm.createDirectory(at: stageDirectory, withIntermediateDirectories: false)
                #if os(iOS)
                try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                     ofItemAtPath: stageDirectory.path)
                #endif
                let stagedURL = stageDirectory.appendingPathComponent(storeURL.lastPathComponent)
                let originalItemCount = if fm.fileExists(atPath: legacyURL.path) && !fm.fileExists(atPath: abandonedLegacy.path) {
                    try Self.cloneSQLiteStore(from: legacyURL, to: stagedURL)
                } else { 0 }
                let expected = try prepareStage(at: stagedURL, legacySelectedID: legacySelectedID)
                let checked = try verifyStage(at: stagedURL)
                guard checked == expected, checked.items == originalItemCount else {
                    throw SharedShoppingStoreError.migrationVerificationFailed
                }
                try schemaMarker.write(to: stageDirectory.appendingPathComponent(schemaMarkerName), options: .atomic)
                try beforePublish()
                try fm.moveItem(at: stageDirectory, to: liveDirectory)
            }
            guard fm.fileExists(atPath: storeURL.path) else { throw SharedShoppingStoreError.notPrepared }
            let container = try ShoppingLists.open(configuration: configuration(at: storeURL))
            container.mainContext.autosaveEnabled = false
            try ShoppingLists.prepare(container.mainContext, legacySelectedID: legacySelectedID)
            if (try? Data(contentsOf: schemaMarkerURL)) != schemaMarker {
                try schemaMarker.write(to: schemaMarkerURL, options: .atomic)
            }
            return (container, !hadSchema)
        }
    }

    /// Does not create, backfill or repair a store when called by an extension.
    func openPrepared(readOnly: Bool = false) throws -> ModelContainer {
        guard (try? Data(contentsOf: schemaMarkerURL)) == schemaMarker,
              FileManager.default.fileExists(atPath: storeURL.path) else {
            throw SharedShoppingStoreError.notPrepared
        }
        return try ShoppingLists.open(configuration: configuration(at: storeURL, readOnly: readOnly))
    }

    @MainActor
    private func prepareStage(at url: URL, legacySelectedID: UUID?) throws -> StoreSummary {
        let container = try ShoppingLists.open(configuration: configuration(at: url))
        let context = container.mainContext
        context.autosaveEnabled = false
        try ShoppingLists.prepare(context, legacySelectedID: legacySelectedID)
        return try StoreSummary(context: context)
    }

    @MainActor
    private func verifyStage(at url: URL) throws -> StoreSummary {
        try Self.checkSQLiteStore(at: url)
        let container = try ShoppingLists.open(configuration: configuration(at: url))
        return try StoreSummary(context: container.mainContext)
    }

    private struct StoreSummary: Equatable {
        let items: Int
        let lists: Int
        let memberships: Int

        init(context: ModelContext) throws {
            items = try context.fetchCount(FetchDescriptor<GroceryItem>())
            lists = try context.fetchCount(FetchDescriptor<GroceryList>())
            memberships = try context.fetchCount(FetchDescriptor<GroceryMembership>())
        }
    }

    /// Recovery resets only the shared store and never falls back to the private
    /// copy after the user explicitly confirmed starting over.
    func resetAfterConfirmation() throws {
        try withLock {
            try Data().write(to: abandonedLegacy, options: .atomic)
            let fm = FileManager.default
            for path in [liveDirectory, stageDirectory, writeStamp, widgetListsURL, shareDestinationsURL, syncSidecarURL, shareQueue.directory] where fm.fileExists(atPath: path.path) {
                try fm.removeItem(at: path)
            }
        }
    }

    func withLock<T>(wait: DispatchTimeInterval = .milliseconds(250), _ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let descriptor = Darwin.open(root.appendingPathComponent("StoreLock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(descriptor) }
        let deadline = DispatchTime.now() + wait
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let reason = errno
            guard reason == EWOULDBLOCK || reason == EINTR else {
                throw POSIXError(.init(rawValue: reason) ?? .EIO)
            }
            guard DispatchTime.now() < deadline else { throw SharedShoppingStoreError.busy }
            Thread.sleep(forTimeInterval: 0.01)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    func widgetWriteStamp() throws -> Data? {
        do { return try Data(contentsOf: writeStamp) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    /// Write the stamp *before* saving, under the same lock. An interrupted
    /// save can cost a refresh, but a committed tick cannot lack a stamp.
    private func announceWidgetWrite() throws {
        try Data(UUID().uuidString.utf8).write(to: writeStamp, options: .atomic)
    }

    private static func openSQLite(at url: URL, flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw SharedShoppingStoreError.invalidSQLiteStore
        }
        sqlite3_busy_timeout(handle, 250)
        return handle
    }

    /// SQLite's backup API includes committed WAL pages without altering the
    /// private original or copying live database and sidecar files separately.
    private static func cloneSQLiteStore(from original: URL, to copy: URL) throws -> Int {
        let source = try openSQLite(at: original, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(source) }
        // Hold one read snapshot so the count and backup include the same WAL
        // pages. All supported private schemas contain the GroceryItem table.
        guard sqlite3_exec(source, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw SharedShoppingStoreError.invalidSQLiteStore
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(source, "SELECT count(*) FROM ZGROCERYITEM", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { throw SharedShoppingStoreError.invalidSQLiteStore }
        let originalItemCount = Int(sqlite3_column_int64(statement, 0))
        let target = try openSQLite(at: copy, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { sqlite3_close(target) }
        guard let backup = sqlite3_backup_init(target, "main", source, "main") else {
            throw SharedShoppingStoreError.invalidSQLiteStore
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else { throw SharedShoppingStoreError.invalidSQLiteStore }
        return originalItemCount
    }

    private static func checkSQLiteStore(at url: URL) throws {
        let handle = try openSQLite(at: url, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, "PRAGMA quick_check", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let answer = sqlite3_column_text(statement, 0),
              String(cString: answer) == "ok", sqlite3_step(statement) == SQLITE_DONE else {
            throw SharedShoppingStoreError.invalidSQLiteStore
        }
    }
}

struct WidgetItemTick: Sendable, Equatable {
    let listID: UUID
    let itemID: UUID
    let expectedRevision: UUID?
}

extension SharedShoppingStore {
    @MainActor
    @discardableResult
    func tick(_ action: WidgetItemTick, availableListIDs: () throws -> Set<UUID>) throws -> Bool {
        try withLock {
            guard try availableListIDs().contains(action.listID) else { return false }
            let container = try openPrepared()
            let context = container.mainContext
            context.autosaveEnabled = false
            let id = action.itemID
            guard let item = try context.fetch(FetchDescriptor<GroceryItem>(predicate: #Predicate { $0.id == id })).first,
                  item.listIDs.contains(action.listID), item.status == .pending,
                  item.statusRevision == action.expectedRevision else { return false }
            try announceWidgetWrite()
            item.widgetPreviousStatusRevision = item.statusRevision
            item.status = .added
            item.widgetTickRevision = item.statusRevision
            if item.paprikaReminderID != nil { item.widgetReminderWritePending = true }
            try context.save()
            return true
        }
    }

    /// Retain a concurrent local name/quantity/order edit while incorporating
    /// the newly committed status. A local explicit status change takes
    /// precedence when its model revision already differs from the tapped one.
    @MainActor
    func mergeWidgetChanges(into context: ModelContext) throws {
        let container = try openPrepared()
        let fresh = container.mainContext
        let changed = try fresh.fetch(FetchDescriptor<GroceryItem>(predicate: #Predicate { $0.widgetTickRevision != nil }))
        let current = try context.fetch(FetchDescriptor<GroceryItem>())
        let localRows = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        for source in changed {
            // A PersistentIdentifier belongs to its coordinator; the app and
            // the fresh reader agree on the item's stored UUID.
            guard let item = localRows[source.id], !item.isDeleted else { continue }
            let wasPending = item.statusRevision == source.widgetPreviousStatusRevision
            if wasPending {
                item.statusRawValue = source.statusRawValue
                item.statusRevision = source.statusRevision
            }
            item.widgetReminderWritePending = source.widgetReminderWritePending
            // The app has incorporated the status and durable Reminder flag.
            // Do not reconsider this historical tick on the next write stamp.
            item.widgetPreviousStatusRevision = nil
            item.widgetTickRevision = nil
        }
    }
}

extension SharedShoppingStore {
    /// The share extension's read-only copy of the destinations the app
    /// currently offers. Availability is re-checked at ingestion, so a stale
    /// snapshot can cost one retry but never writes to the wrong list.
    func shareDestinations() throws -> ShareImportSnapshot {
        try JSONDecoder().decode(ShareImportSnapshot.self, from: Data(contentsOf: shareDestinationsURL))
    }

    @discardableResult
    func publishShareDestinations(_ snapshot: ShareImportSnapshot) throws -> Bool {
        try withLock {
            if (try? shareDestinations()) == snapshot { return false }
            try JSONEncoder().encode(snapshot).write(to: shareDestinationsURL, options: .atomic)
            return true
        }
    }
}
