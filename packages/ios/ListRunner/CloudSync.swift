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
    // The sharing-test variant (separate bundle ID, Debug-only target) uses
    // its own development container so test records can never mix with the
    // real app's container or zones.
    static let containerIdentifier: String = {
        #if LISTRUNNER_SHARING_TEST
        return "iCloud.com.adrianzafir.listrunner.sharingtest"
        #else
        return "iCloud.com.adrianzafir.listrunner"
        #endif
    }()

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
            applyZoneDeletions(changes.deletions.map(\.zoneID))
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
                if let result = try? await database.records(
                    matching: CKQuery(recordType: recordType, predicate: NSPredicate(value: true)),
                    inZoneWith: zoneID, desiredKeys: nil, resultsLimit: 1000) {
                    ids.append(contentsOf: result.matchResults.map(\.0))
                }
            }
            guard !ids.isEmpty else { continue }
            try? await database.modifyRecords(saving: [], deleting: ids)
        }
    }

    private func applyItem(_ remote: SyncItem, zone: SyncZone, context: ModelContext) -> Bool {
        let existing = fetchItem(remote.id, context: context)
        let local = existing.map { syncItem(from: $0) }
        guard let merged = SyncPlanner.applyingRemoteItem(remote, local: local,
                                                          pendingDeletes: pendingDeleteNames,
                                                          zone: zone, into: &state) else { return false }
        let item: GroceryItem
        if let existing {
            item = existing
        } else {
            item = GroceryItem(name: merged.name, amount: merged.quantityAmount,
                               unit: merged.quantityUnit, position: 0, listID: nil)
            item.id = merged.id
            context.insert(item)
        }
        item.name = merged.name
        item.searchTerm = merged.searchTerm
        item.quantityAmount = merged.quantityAmount
        item.quantityUnit = merged.quantityUnit
        item.status = merged.status
        item.originStoreID = merged.originStoreID

        // Memberships that arrived before this item (and whose list has
        // since been joined) now apply.
        let drained = state.pendingMemberships.filter { $0.itemID == merged.id && state.assignment(forRemoteList: $0.listID) != nil }
        for entry in drained {
            state.pendingMemberships.removeAll { $0.key == entry.key }
            _ = applyMembership(entry.asSyncMembership, zone: entry.zone ?? zone, context: context)
        }
        return true
    }

    private func applyMembership(_ remote: SyncMembership, zone: SyncZone, context: ModelContext) -> Bool {
        // Foreign group memberships for a list not yet joined stay buffered.
        if zone.isShareGroup, !zone.isOwnedByCurrentUser, state.assignment(forRemoteList: remote.listID) == nil {
            state.buffer(remote, in: zone)
            sidecarStore.save(state)
            return false
        }
        guard let item = fetchItem(remote.itemID, context: context) else {
            state.buffer(remote, in: zone)
            sidecarStore.save(state)
            return false
        }
        let localID = localListID(forRemote: remote.listID)
        let localRow = item.membership(in: localID)
        let key = "\(remote.itemID.uuidString)/\(remote.listID.uuidString)"
        let local = localRow.map {
            SyncMembership(itemID: remote.itemID, listID: remote.listID, position: $0.position,
                           positionStamp: state.memberships[key]?.stamp ?? .unknown)
        }
        let merged = SyncPlanner.applyingRemoteMembership(remote, local: local, zone: zone, into: &state)
        if let localRow {
            localRow.position = merged.position
        } else {
            context.insert(GroceryMembership(item: item, listID: localID, position: merged.position))
        }
        ShoppingLists.normalizeLegacyMirror(item)
        enableStore(forListID: localID)
        return true
    }

    @discardableResult
    private func applyList(_ remote: SyncList, zone: SyncZone, context: ModelContext) -> Bool {
        if zone.isShareGroup, !zone.isOwnedByCurrentUser, state.assignment(forRemoteList: remote.id) == nil {
            let pending = PendingSharedList(remoteListID: remote.id, ownerRawValue: remote.ownerRawValue,
                                            zoneName: zone.name, ownerName: zone.ownerName,
                                            sharedByName: sharedByName(forZone: zone))
            state.pendingLists[remote.id.uuidString] = pending
            republishAcceptances()
            sidecarStore.save(state)
            return false
        }
        let localID = localListID(forRemote: remote.id)
        let existing = (try? context.fetch(FetchDescriptor<GroceryList>(
            predicate: #Predicate { $0.id == localID })))?.first
        var changed = false
        if existing == nil {
            context.insert(GroceryList(id: localID, storeID: remote.ownerRawValue))
            changed = true
        }
        state.lists[remote.id.uuidString] = SyncedList(id: remote.id, ownerRawValue: remote.ownerRawValue,
                                                       zoneName: zone.name, ownerName: zone.ownerName)
        return changed
    }

    private func deleteMembership(itemID: UUID, remoteListID: UUID, context: ModelContext) {
        let localID = localListID(forRemote: remoteListID)
        guard let item = fetchItem(itemID, context: context),
              let row = item.membership(in: localID) else { return }
        context.delete(row)
        ShoppingLists.normalizeLegacyMirror(item)
    }

    // Synced rows for a store that is off here turn it on (plan.md): the
    // store-disable rule must never hide synced rows. Separate shared
    // lists stay visible on their own and do not enable the base store.
    private func enableStore(forListID listID: UUID) {
        guard let owner = ListOwner(listID: listID), owner != .inbox, let store = owner.store else { return }
        var visible = defaults.stringArray(forKey: "visibleStoreIDs.v1") ?? []
        if !visible.contains(store.rawValue) {
            visible.append(store.rawValue)
            defaults.set(visible, forKey: "visibleStoreIDs.v1")
        }
        var known = defaults.stringArray(forKey: "knownStoreIDs.v1") ?? []
        if !known.contains(store.rawValue) {
            known.append(store.rawValue)
            defaults.set(known, forKey: "knownStoreIDs.v1")
        }
    }

    // MARK: ID mapping

    private func remoteListID(forLocal id: UUID) -> UUID {
        state.assignment(forLocalList: id)?.remoteListID ?? id
    }

    private func localListID(forRemote id: UUID) -> UUID {
        state.assignment(forRemoteList: id)?.localListID ?? id
    }

    // MARK: Sharing (step 4)

    // Zone assignments for lists this person has shared or joined.
    var assignments: [SyncZoneAssignment] { Array(state.zoneAssignments.values) }

    func assignment(forLocalList id: UUID) -> SyncZoneAssignment? {
        state.assignment(forLocalList: id)
    }

    // My own share groups (zones I own that lists have been moved into).
    var myShareGroups: [SyncZone] {
        var zones = Set<SyncZone>()
        for assignment in state.zoneAssignments.values {
            if let zone = assignment.zone, zone.isShareGroup, zone.isOwnedByCurrentUser {
                zones.insert(zone)
            }
        }
        return zones.sorted { $0.name < $1.name }
    }

    private func sharedByName(forZone zone: SyncZone) -> String? {
        for entry in state.pendingGroupZones {
            let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0] == zone.name, !parts[1].isEmpty { return parts[1] }
        }
        return nil
    }

    // "Later" on the acceptance sheet: hide for this session only; the
    // pending list stays in the sidecar and returns next launch.
    func dismissAcceptance(_ request: ShareAcceptanceRequest) {
        dismissedAcceptanceIDs.insert(request.remoteListID)
        pendingAcceptances.removeAll { $0.remoteListID == request.remoteListID }
    }

    private func republishAcceptances() {
        pendingAcceptances = state.pendingLists.values
            .filter { !dismissedAcceptanceIDs.contains($0.remoteListID) }
            .map {
            ShareAcceptanceRequest(remoteListID: $0.remoteListID, ownerRawValue: $0.ownerRawValue,
                                   zone: $0.zone ?? SyncZone(.group(UUID()), ownerName: $0.ownerName),
                                   sharedByName: $0.sharedByName)
        }.sorted { $0.listTitle < $1.listTitle }
    }

    // The user tapped a Share link: remember the group zone (with who
    // shared it) and fetch its records; joining happens from the sheet.
    func acceptShare(metadata: CKShare.Metadata) {
        guard let zone = SyncZone(zoneID: metadata.share.recordID.zoneID) else { return }
        let sharedBy = metadata.share.owner.userIdentity.nameComponents.map {
            PersonNameComponentsFormatter().string(from: $0)
        }
        let entry = "\(zone.name)|\(sharedBy ?? "")"
        if !state.pendingGroupZones.contains(entry) {
            state.pendingGroupZones.append(entry)
        }
        for (key, pending) in state.pendingLists where pending.zoneName == zone.name && pending.ownerName == zone.ownerName {
            if let sharedBy {
                var updated = pending
                updated.sharedByName = sharedBy
                state.pendingLists[key] = updated
            }
        }
        sidecarStore.save(state)
        republishAcceptances()
        makeSharedEngineIfNeeded()
        let engine = sharedEngine
        Task { try? await engine?.fetchChanges() }
    }

    enum JoinMode { case merge, separate }

    // Apply the acceptance-sheet choice. Merge mode makes the shared list
    // this person's own list for that store (existing items move in with
    // the zone migration; duplicates are not merged). Separate mode
    // creates a local alias list ("Coles · Sam").
    @discardableResult
    func joinSharedList(_ request: ShareAcceptanceRequest, mode: JoinMode) -> Bool {
        guard let base = request.baseStore else { return false }
        let zone = request.zone
        let ownerName = request.sharedByName ?? "someone"
        let localID: UUID
        switch mode {
        case .merge:
            localID = base.listID
        case .separate:
            localID = SyncListAlias.localID(forRemoteList: request.remoteListID, in: zone)
        }
        let context = modelContainer.mainContext
        if mode == .separate {
            let existing = (try? context.fetch(FetchDescriptor<GroceryList>(
                predicate: #Predicate { $0.id == localID })))?.first
            if existing == nil {
                context.insert(GroceryList(id: localID, storeID: base.rawValue))
                context.insert(SharedListMetadata(listID: localID,
                                                  displayName: "\(base.displayName) · \(ownerName)",
                                                  ownerName: ownerName))
            }
        }
        state.zoneAssignments[localID.uuidString] = SyncZoneAssignment(
            localListID: localID, remoteListID: request.remoteListID,
            zoneName: zone.name, ownerName: zone.ownerName,
            sharedByName: zone.isOwnedByCurrentUser ? nil : ownerName)
        state.pendingLists.removeValue(forKey: request.remoteListID.uuidString)
        let hasMorePendingInZone = state.pendingLists.values.contains { $0.zoneName == zone.name }
        if !hasMorePendingInZone {
            state.pendingGroupZones.removeAll { entry in
                entry.split(separator: "|", maxSplits: 1).first.map(String.init) == zone.name
            }
        }
        pendingAcceptances.removeAll { $0.remoteListID == request.remoteListID }
        sidecarStore.save(state)
        if mode == .merge { enableStore(forListID: localID) }

        // Drain memberships buffered for this list, then sync both ways.
        let drained = state.pendingMemberships.filter { $0.listID == request.remoteListID }
        for entry in drained {
            state.pendingMemberships.removeAll { $0.key == entry.key }
            _ = applyMembership(entry.asSyncMembership, zone: entry.zone ?? zone, context: context)
        }
        try? context.save()
        sidecarStore.save(state)
        makeSharedEngineIfNeeded()
        scheduleSend()
        return true
    }

    // Lists… restrictions (step 5): candidates in a different share
    // group than the item's current one (or any group when the item
    // somehow spans two) are blocked.
    func blockedOwners(forItemListIDs listIDs: [UUID], candidates: [ListOwner]) -> Set<ListOwner> {
        let blocked = state.blockedLocalListIDs(forItemOn: listIDs, candidates: candidates.map(\.listID))
        return Set(candidates.filter { blocked.contains($0.listID) })
    }

    // Items on `listID` that must be copied because they are also on a
    // list in a different share group (plan.md copy warning).
    func itemsNeedingCopies(beforeSharing listID: UUID, into zone: SyncZone) -> [UUID] {
        let context = modelContainer.mainContext
        let items = (try? context.fetch(FetchDescriptor<GroceryItem>())) ?? []
        let plan = state.zonePlan()
        return plan.itemsNeedingCopies(beforeMoving: remoteListID(forLocal: listID), into: zone,
                                       items: items.map { SyncZonePlan.ItemLists(id: $0.id, listIDs: $0.listIDs.map { remoteListID(forLocal: $0) }) })
    }

    // Create a new share-group zone (no list assigned yet, so the caller
    // can run the copy check before anything moves).
    func createGroupZone() async throws -> SyncZone {
        let zone = SyncZone(.group(UUID()))
        _ = try await CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase.save(CKRecordZone(zoneID: zone.zoneID))
        return zone
    }

    // Create a new share-group zone and move the list into it. Records
    // migrate on the next send (delete + re-create, same IDs).
    func createShareGroup(forList localID: UUID) async throws -> SyncZone {
        let zone = try await createGroupZone()
        assign(localID: localID, remoteListID: localID, to: zone)
        return zone
    }

    // Add a list to an existing own share group (same people).
    func addList(_ localID: UUID, toGroup zone: SyncZone) {
        assign(localID: localID, remoteListID: localID, to: zone)
    }

    private func assign(localID: UUID, remoteListID: UUID, to zone: SyncZone) {
        state.zoneAssignments[localID.uuidString] = SyncZoneAssignment(
            localListID: localID, remoteListID: remoteListID, zoneName: zone.name, ownerName: zone.ownerName)
        sidecarStore.save(state)
        outstandingPlan = nil
        scheduleSend()
    }

    // Duplicate items that span another share group so the shared list
    // gets its own copy (plan.md): the copy takes the memberships on the
    // target group's lists, the original keeps the rest.
    func copyCrossGroupItems(forList localID: UUID, into zone: SyncZone) {
        let context = modelContainer.mainContext
        let needing = itemsNeedingCopies(beforeSharing: localID, into: zone)
        guard !needing.isEmpty else { return }
        let targetLocalIDs = Set(state.zoneAssignments.values.filter { $0.zoneName == zone.name && $0.ownerName == zone.ownerName }.map(\.localListID)).union([localID])
        let allItems = (try? context.fetch(FetchDescriptor<GroceryItem>())) ?? []
        for itemID in needing {
            guard let original = allItems.first(where: { $0.id == itemID }) else { continue }
            let copy = GroceryItem(name: original.name, amount: original.quantityAmount,
                                   unit: original.quantityUnit, position: 0, listID: nil)
            copy.searchTerm = original.searchTerm
            copy.quantityAmount = original.quantityAmount
            copy.quantityUnit = original.quantityUnit
            copy.status = original.status
            copy.originStoreID = original.originStoreID
            copy.productURL = original.productURL
            context.insert(copy)
            for membership in original.liveMemberships where targetLocalIDs.contains(membership.listID) {
                context.insert(GroceryMembership(item: copy, listID: membership.listID, position: membership.position))
                context.delete(membership)
            }
            ShoppingLists.normalizeLegacyMirror(original)
            ShoppingLists.normalizeLegacyMirror(copy)
        }
        try? context.save()
        outstandingPlan = nil
        scheduleSend()
    }

    func sharingControllerData(for zone: SyncZone, title: String) async throws -> (CKShare, CKContainer) {
        (try await ckShare(for: zone, title: title), CKContainer(identifier: Self.containerIdentifier))
    }

    func ckShare(for zone: SyncZone, title: String) async throws -> CKShare {
        // Reuse the zone-wide share when one already exists.
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.zoneID)
        if let record = try? await CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase.record(for: shareID),
           let existing = record as? CKShare {
            return existing
        }
        let share = CKShare(recordZoneID: zone.zoneID)
        share[CKShare.SystemFieldKey.title] = title as NSString
        return share
    }

    // DEBUG/UI-test fixture: pretend my Woolworths list is in my own
    // share group, so Stop Sharing can be exercised offline.
    func injectFakeOwnSharedListForTesting() {
        let zone = SyncZone(.group(UUID()))
        state.zoneAssignments[StoreID.woolworths.listID.uuidString] = SyncZoneAssignment(
            localListID: StoreID.woolworths.listID, remoteListID: StoreID.woolworths.listID,
            zoneName: zone.name, ownerName: zone.ownerName)
        sidecarStore.save(state)
    }

    // DEBUG/UI-test fixture: publish one fake acceptance so the sheet can
    // be exercised without a second iCloud account.
    func injectFakeAcceptanceForTesting() {
        let zone = SyncZone(.group(UUID()), ownerName: "_sam")
        let remote = StoreID.woolworths.listID
        state.pendingLists[remote.uuidString] = PendingSharedList(
            remoteListID: remote, ownerRawValue: StoreID.woolworths.rawValue,
            zoneName: zone.name, ownerName: zone.ownerName, sharedByName: "Sam")
        state.pendingGroupZones.append("\(zone.name)|Sam")
        sidecarStore.save(state)
        republishAcceptances()
    }

    // MARK: Local snapshots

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
