import CloudKit
import Foundation
import SwiftData

enum SyncAvailability: Equatable {
    case unknown
    case available
    case unavailable(String)
    case off
}

// One acceptance waiting for the join choice (step 4): someone shared a
// list; the person picks "Use as My … List" or "Add as Separate List".
struct ShareAcceptanceRequest: Identifiable, Equatable, Sendable {
    var remoteListID: UUID
    var ownerRawValue: String
    var zone: SyncZone
    var sharedByName: String?

    var id: UUID { remoteListID }
    var baseStore: StoreID? { StoreID(rawValue: ownerRawValue) }
    var sharedByText: String { sharedByName ?? "Someone" }
    var listTitle: String { baseStore?.displayName ?? ownerRawValue }
}

// Sync across own devices (step 3, private database) plus share groups
// (step 4): one CKSyncEngine for the private database and, when this
// person participates in someone else's share group, one for the shared
// database. A single sidecar state and planner serve both; each engine
// is handed only the records for zones it owns. SwiftData stays the
// only store and the UI's only source. Behind SyncFeature throughout:
// with the switch off (all Release builds until step 7) this is never
// started, and without an iCloud account it stays idle.
@MainActor
final class CloudSyncCoordinator: NSObject, ObservableObject, CKSyncEngineDelegate {
    static let containerIdentifier = "iCloud.com.adrianzafir.listrunner"

    @Published private(set) var availability: SyncAvailability = .unknown
    @Published private(set) var pendingAcceptances: [ShareAcceptanceRequest] = []

    private let modelContainer: ModelContainer
    private let defaults: UserDefaults
    private let sidecarStore: SyncSidecarStore
    private var state: SyncSidecarState
    private var privateEngine: CKSyncEngine?
    private var sharedEngine: CKSyncEngine?
    private var pendingDeleteNames: Set<String> = []
    private var dismissedAcceptanceIDs: Set<UUID> = []
    private var outstandingPlan: SyncSendPlan?
    private var servedPrivate = false
    private var servedShared = false

    init(modelContainer: ModelContainer, defaults: UserDefaults, sidecarStore: SyncSidecarStore) {
        self.modelContainer = modelContainer
        self.defaults = defaults
        self.sidecarStore = sidecarStore
        var loaded = sidecarStore.load()
        if loaded.deviceID.isEmpty {
            if let existing = defaults.string(forKey: "icloudSyncDeviceID.v1") {
                loaded.deviceID = existing
            } else {
                loaded.deviceID = UUID().uuidString
                defaults.set(loaded.deviceID, forKey: "icloudSyncDeviceID.v1")
            }
        }
        state = loaded
        super.init()
        republishAcceptances()
    }

    // MARK: Lifecycle

    func startIfEnabled() {
        guard SyncFeature.isOn(in: defaults) else {
            availability = .off
            return
        }
        guard privateEngine == nil else { return }
        // Off the main actor and off the launch path: accountStatus can
        // block for seconds without an iCloud account, and launch must
        // stay responsive (this runs during LocalDataController.open()).
        Task.detached(priority: .utility) { [weak self] in
            let status = try? await CKContainer(identifier: Self.containerIdentifier).accountStatus()
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard status == .available, self.privateEngine == nil else {
                    if self.availability == .unknown {
                        self.availability = .unavailable("iCloud is not available on this device. Sign in to iCloud to sync your lists.")
                    }
                    return
                }
                self.availability = .available
                self.makePrivateEngine()
                self.makeSharedEngineIfNeeded()
            }
            guard let self else { return }
            try? await MainActor.run { self.privateEngine }?.fetchChanges()
            try? await MainActor.run { self.sharedEngine }?.fetchChanges()
            await MainActor.run { self.scheduleSend() }
        }
    }

    func stop() {
        privateEngine = nil
        sharedEngine = nil
        availability = .off
    }

    func scheduleSend() {
        let priv = privateEngine
        let shared = sharedEngine
        Task {
            try? await priv?.sendChanges()
            try? await shared?.sendChanges()
        }
    }

    private func makePrivateEngine() {
        guard privateEngine == nil else { return }
        let container = CKContainer(identifier: Self.containerIdentifier)
        let serialization = state.engineState.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        var configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: self)
        configuration.automaticallySync = true
        privateEngine = CKSyncEngine(configuration)
    }

    private func makeSharedEngineIfNeeded() {
        guard sharedEngine == nil else { return }
        guard needsSharedEngine else { return }
        let container = CKContainer(identifier: Self.containerIdentifier)
        let serialization = state.sharedEngineState.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        var configuration = CKSyncEngine.Configuration(
            database: container.sharedCloudDatabase,
            stateSerialization: serialization,
            delegate: self)
        configuration.automaticallySync = true
        sharedEngine = CKSyncEngine(configuration)
        let engine = sharedEngine
        Task { try? await engine?.fetchChanges() }
    }

    private var needsSharedEngine: Bool {
        if !state.zoneAssignments.values.filter({ !$0.zoneName.isEmpty }).isEmpty,
           state.zoneAssignments.values.contains(where: { assignment in
               guard let zone = assignment.zone else { return false }
               return !zone.isOwnedByCurrentUser
           }) { return true }
        return !state.pendingGroupZones.isEmpty
    }

    // MARK: CKSyncEngineDelegate

    nonisolated func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        await MainActor.run { CKSyncEngine.FetchChangesOptions(scope: .zoneIDs(desiredZoneIDs(forPrivateEngine: syncEngine === privateEngine))) }
    }

    nonisolated func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await MainActor.run { makeSendBatch(forPrivateEngine: syncEngine === privateEngine) }
    }

    nonisolated func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await MainActor.run { handle(event, fromPrivateEngine: syncEngine === privateEngine) }
    }

    private func handle(_ event: CKSyncEngine.Event, fromPrivateEngine: Bool) {
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                if fromPrivateEngine { state.engineState = data } else { state.sharedEngineState = data }
                sidecarStore.save(state)
            }
        case .accountChange:
            if privateEngine != nil || sharedEngine != nil {
                availability = .unavailable("iCloud is not available on this device. Sign in to iCloud to sync your lists.")
            }
        case .fetchedRecordZoneChanges(let changes):
            applyFetched(changes)
        case .fetchedDatabaseChanges(let changes):
            applyZoneDeletions(changes.deletions.map(\.recordZoneID))
        case .sentRecordZoneChanges(let sent):
            for id in sent.deletedRecordIDs {
                pendingDeleteNames.remove(id.recordName)
            }
        default:
            break
        }
    }

    // MARK: Send

    private func makeSendBatch(forPrivateEngine: Bool) -> CKSyncEngine.RecordZoneChangeBatch? {
        if outstandingPlan == nil {
            outstandingPlan = computePlan()
            if outstandingPlan == nil { return CKSyncEngine.RecordZoneChangeBatch() }
            servedPrivate = false
            servedShared = false
        }
        guard let plan = outstandingPlan else { return CKSyncEngine.RecordZoneChangeBatch() }
        makeSharedEngineIfNeeded()
        let sharedNeeded = sharedEngine != nil
        if forPrivateEngine { servedPrivate = true } else { servedShared = true }
        let done = (servedPrivate || !forPrivateEngine && privateEngine == nil)
            && (servedShared || !sharedNeeded)

        var records: [CKRecord] = []
        for (item, zone) in plan.items where zone.isOwnedByCurrentUser == forPrivateEngine {
            records.append(SyncRecordCoder.record(for: item, in: zone.zoneID))
        }
        for (membership, zone) in plan.memberships where zone.isOwnedByCurrentUser == forPrivateEngine {
            records.append(SyncRecordCoder.record(for: membership, in: zone.zoneID))
        }
        for (list, zone) in plan.lists where zone.isOwnedByCurrentUser == forPrivateEngine {
            records.append(SyncRecordCoder.record(for: list, in: zone.zoneID))
        }
        let deletions = plan.deletions
            .filter { $0.zone.isOwnedByCurrentUser == forPrivateEngine }
            .map { CKRecord.ID(recordName: $0.name, zoneID: $0.zone.zoneID) }
        if done { outstandingPlan = nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: records, recordIDsToDelete: deletions, atomicByZone: true)
    }

    private func computePlan() -> SyncSendPlan? {
        let context = modelContainer.mainContext
        let items = (try? context.fetch(FetchDescriptor<GroceryItem>())) ?? []
        let membershipRows = (try? context.fetch(FetchDescriptor<GroceryMembership>())) ?? []
        let lists = (try? context.fetch(FetchDescriptor<GroceryList>())) ?? []

        let localItemIDs = Set(items.map(\.id))
        var plannerMemberships: [SyncMembership] = membershipRows
            .filter { !$0.isDeleted && $0.item != nil }
            .map { SyncMembership(itemID: $0.item!.id, listID: remoteListID(forLocal: $0.listID), position: $0.position) }
        // Memberships fetched for lists not yet joined stay in the plan
        // inputs so pending foreign records are never mistaken for local
        // deletions; only for items that exist locally.
        for pending in state.pendingMemberships where localItemIDs.contains(pending.itemID) {
            if state.assignment(forRemoteList: pending.listID) == nil {
                plannerMemberships.append(pending.asSyncMembership)
            }
        }

        let now = SyncStamp(date: Date(), device: state.deviceID)
        let plan = SyncPlanner.planSend(
            items: items.map { syncItem(from: $0) },
            memberships: plannerMemberships,
            lists: lists.map { SyncList(id: remoteListID(forLocal: $0.id), ownerRawValue: $0.storeID) },
            zones: state.zonePlan(), last: state, now: now)
        state = plan.newState
        sidecarStore.save(state)
        for deletion in plan.deletions { pendingDeleteNames.insert(deletion.name) }
        return plan
    }

    private func desiredZoneIDs(forPrivateEngine: Bool) -> [CKRecordZone.ID] {
        let context = modelContainer.mainContext
        var zones = Set<SyncZone>()
        if let lists = try? context.fetch(FetchDescriptor<GroceryList>()) {
            for list in lists {
                let remote = remoteListID(forLocal: list.id)
                zones.insert(state.zonePlan().zone(forList: remote))
            }
        }
        for synced in state.items.values { if let zone = synced.zone { zones.insert(zone) } }
        for synced in state.memberships.values { if let zone = synced.zone { zones.insert(zone) } }
        for pending in state.pendingLists.values { if let zone = pending.zone { zones.insert(zone) } }
        for entry in state.pendingGroupZones {
            let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2, let kind = SyncZone.kind(named: parts[0]) {
                zones.insert(SyncZone(kind, ownerName: parts[1]))
            }
        }
        return zones.filter { $0.isOwnedByCurrentUser == forPrivateEngine }.map(\.zoneID)
    }

    // MARK: Fetch apply

    private func applyFetched(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        let context = modelContainer.mainContext
        var changed = false
        // Step 6: an owner taking a list out of a share group deletes its
        // list record (and, in the same batch, its item/membership
        // records from this database). Participants keep a private copy:
        // remember those items now, suppress their deletions below, and
        // fold the list after the batch applies.
        var foldedRemoteIDs = Set<UUID>()
        for deletion in changes.deletions {
            if case .list(let remoteID) = SyncRecordName.parse(deletion.recordID.recordName),
               let assignment = state.assignment(forRemoteList: remoteID),
               assignment.zone?.isOwnedByCurrentUser == false {
                foldedRemoteIDs.insert(remoteID)
            }
        }
        var preservedItemIDs = Set<UUID>()
        if !foldedRemoteIDs.isEmpty,
           let allItems = try? context.fetch(FetchDescriptor<GroceryItem>()) {
            for remoteID in foldedRemoteIDs {
                let localID = localListID(forRemote: remoteID)
                preservedItemIDs.formUnion(allItems.filter { $0.listIDs.contains(localID) }.map(\.id))
            }
        }
        for modification in changes.modifications {
            let record = modification.record
            guard let zone = SyncZone(zoneID: record.recordID.zoneID) else { continue }
            switch SyncRecordName.parse(record.recordID.recordName) {
            case .item:
                if let remote = SyncRecordCoder.item(from: record),
                   applyItem(remote, zone: zone, context: context) { changed = true }
            case .membership:
                if let remote = SyncRecordCoder.membership(from: record),
                   applyMembership(remote, zone: zone, context: context) { changed = true }
            case .list:
                if let remote = SyncRecordCoder.list(from: record),
                   applyList(remote, zone: zone, context: context) { changed = true }
            case nil:
                continue
            }
        }
        for deletion in changes.deletions {
            let recordID = deletion.recordID
            guard SyncZone(zoneID: recordID.zoneID) != nil else { continue }
            switch SyncRecordName.parse(recordID.recordName) {
            case .item(let id):
                if preservedItemIDs.contains(id) { continue }
                if let item = fetchItem(id, context: context) {
                    context.delete(item)
                    changed = true
                }
                state.items.removeValue(forKey: id.uuidString)
                state.memberships = state.memberships.filter { $0.value.itemID != id }
                state.pendingMemberships.removeAll { $0.itemID == id }
            case .membership(let itemID, let remoteListID):
                if foldedRemoteIDs.contains(remoteListID) { continue }
                deleteMembership(itemID: itemID, remoteListID: remoteListID, context: context)
                state.memberships.removeValue(forKey: "\(itemID.uuidString)/\(remoteListID.uuidString)")
                state.pendingMemberships.removeAll { $0.itemID == itemID && $0.listID == remoteListID }
                changed = true
            case .list(let id):
                // Store lists are permanent; a list-record delete only
                // cleans the sidecar, never local rows (step 6 handles
                // leave/stop folds explicitly).
                state.lists.removeValue(forKey: id.uuidString)
            case nil:
                continue
            }
        }
        for remoteID in foldedRemoteIDs {
            if let assignment = state.assignment(forRemoteList: remoteID) {
                foldAssignment(assignment, context: context)
                changed = true
            }
        }
        outstandingPlan = nil
        if changed { try? context.save() }
        sidecarStore.save(state)
    }

    // The whole share group disappeared (owner stopped sharing or
    // removed this person): fold every joined list in it (step 6).
    private func applyZoneDeletions(_ zoneIDs: [CKRecordZone.ID]) {
        let context = modelContainer.mainContext
        var changed = false
        for zoneID in zoneIDs {
            guard let zone = SyncZone(zoneID: zoneID) else { continue }
            let affected = state.zoneAssignments.values.filter {
                $0.zoneName == zone.name && $0.ownerName == zone.ownerName
            }
            for assignment in affected {
                foldAssignment(assignment, context: context)
                changed = true
            }
            state.pendingLists = state.pendingLists.filter { $0.value.zoneName != zone.name || $0.value.ownerName != zone.ownerName }
            state.pendingGroupZones.removeAll { entry in
                entry.split(separator: "|", maxSplits: 1).first.map(String.init) == zone.name
            }
        }
        guard changed else { return }
        republishAcceptances()
        outstandingPlan = nil
        try? context.save()
        sidecarStore.save(state)
        scheduleSend()
    }

    // End one list's participation in a share group without losing rows:
    // separate lists fold into the owner's own store list; merge-mode and
    // owned lists simply become private again (records re-upload to the
    // private list zone on the next send).
    private func foldAssignment(_ assignment: SyncZoneAssignment, context: ModelContext) {
        if assignment.localListID != assignment.remoteListID {
            let allItems = (try? context.fetch(FetchDescriptor<GroceryItem>())) ?? []
            ShoppingLists.foldListItems(from: assignment.localListID, into: assignment.remoteListID,
                                        allItems: allItems, context: context)
        }
        state.zoneAssignments.removeValue(forKey: assignment.localListID.uuidString)
    }

    // Leave a list shared by someone else (voluntary, from the share dialog).
    func leaveSharedList(localID: UUID) {
        guard let assignment = state.assignment(forLocalList: localID) else { return }
        let context = modelContainer.mainContext
        foldAssignment(assignment, context: context)
        try? context.save()
        sidecarStore.save(state)
        outstandingPlan = nil
        scheduleSend()
    }

    // Stop sharing one of my lists (owner side): it leaves the group and
    // becomes private again; items stay exactly as they are.
    func stopSharingList(localID: UUID) {
        leaveSharedList(localID: localID)
    }

    // Reset Local Data (step 6): delete this person's own CloudKit copies
    // (private zones + own groups) — never anyone else's shared data.
    static func ownCloudZoneIDs(sidecarStore: SyncSidecarStore) -> [CKRecordZone.ID] {
        let state = sidecarStore.load()
        var zones = Set<CKRecordZone.ID>()
        for owner in ListOwner.all { zones.insert(SyncZone(.list(owner.listID)).zoneID) }
        for assignment in state.zoneAssignments.values {
            if let zone = assignment.zone, zone.isOwnedByCurrentUser { zones.insert(zone.zoneID) }
        }
        return Array(zones)
    }

    static func deleteCloudZones(_ zoneIDs: [CKRecordZone.ID]) async {
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        for zoneID in zoneIDs {
            var ids: [CKRecord.ID] = []
            for recordType in [SyncRecordType.list, SyncRecordType.item, SyncRecordType.membership] {
                var cursor: CKQuery.Cursor?
                var safety = 0
                repeat {
                    guard let result = try? await database.records(
                        matching: CKQuery(recordType: recordType, predicate: NSPredicate(value: true)),
                        desiredKeys: nil, resultsLimit: 100, cursor: cursor) else { break }
                    ids.append(contentsOf: result.matchResults.map(\.0))
                    cursor = result.queryCursor
                    safety += 1
                } while cursor != nil && safety < 100
            }
            guard !ids.isEmpty else { continue }
            try? await database.modifyRecords(saving: [], deleting: ids)
        }
    }

    private func syncItem(from item: GroceryItem) -> SyncItem {
        var stamps: [SyncItem.Field: SyncStamp] = [:]
        if let synced = state.items[item.id.uuidString] {
            for (key, stamp) in synced.stamps {
                if let field = SyncItem.Field(rawValue: key) { stamps[field] = stamp }
            }
        }
        return SyncItem(id: item.id, name: item.name, searchTerm: item.searchTerm,
                        quantityAmount: item.quantityAmount, quantityUnit: item.quantityUnit,
                        status: item.status, originStoreID: item.originStoreID, stamps: stamps)
    }

    private func fetchItem(_ id: UUID, context: ModelContext) -> GroceryItem? {
        (try? context.fetch(FetchDescriptor<GroceryItem>(predicate: #Predicate { $0.id == id })))?.first
    }
}
