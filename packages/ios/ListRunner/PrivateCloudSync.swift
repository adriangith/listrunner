import CloudKit
import Foundation
import SwiftData

enum SyncAvailability: Equatable {
    case unknown
    case available
    case unavailable(String)
    case off
}

// Private-database sync across the user's own devices (delivery step 3).
// One CKSyncEngine over the private CloudKit database mirrors SwiftData
// changes out and applies incoming records through the offline planner in
// SyncSidecar.swift. SwiftData stays the UI's only source; the sidecar
// holds stamps, last-synced state and engine state. Everything is behind
// SyncFeature: with the switch off (all Release builds until step 7) this
// type is never started, and without an iCloud account it stays idle.
@MainActor
final class PrivateSyncCoordinator: NSObject, ObservableObject, CKSyncEngineDelegate {
    static let containerIdentifier = "iCloud.com.adrianzafir.listrunner"

    @Published private(set) var availability: SyncAvailability = .unknown

    private let modelContainer: ModelContainer
    private let defaults: UserDefaults
    private let sidecarStore: SyncSidecarStore
    private var state: SyncSidecarState
    private var engine: CKSyncEngine?
    private var pendingDeleteNames: Set<String> = []
    private let zonePlan = SyncZonePlan()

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
    }

    // MARK: Lifecycle

    func startIfEnabled() {
        guard SyncFeature.isOn(in: defaults) else {
            availability = .off
            return
        }
        guard engine == nil else { return }
        // Off the main actor and off the launch path: accountStatus can
        // block for seconds on a device/simulator without an iCloud
        // account, and launch must stay responsive (this runs during
        // LocalDataController.open()).
        Task.detached(priority: .utility) { [weak self] in
            let status = try? await CKContainer(identifier: Self.containerIdentifier).accountStatus()
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard status == .available, self.engine == nil else {
                    if self.availability == .unknown {
                        self.availability = .unavailable("iCloud is not available on this device. Sign in to iCloud to sync your lists.")
                    }
                    return
                }
                self.availability = .available
                self.makeEngine()
            }
            guard let self else { return }
            let engine = await MainActor.run { self.engine }
            try? await engine?.fetchChanges()
            await MainActor.run { self.scheduleSend() }
        }
    }

    private func makeEngine() {
        let container = CKContainer(identifier: Self.containerIdentifier)
        let serialization = state.engineState.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        var configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: self)
        configuration.automaticallySync = true
        engine = CKSyncEngine(configuration)
    }

    func stop() {
        engine = nil
        availability = .off
    }

    func scheduleSend() {
        guard let engine else { return }
        Task { try? await engine.sendChanges() }
    }

    // MARK: CKSyncEngineDelegate

    nonisolated func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        await MainActor.run { CKSyncEngine.FetchChangesOptions(scope: .zoneIDs(desiredZoneIDs())) }
    }

    nonisolated func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await MainActor.run { makeSendBatch() }
    }

    nonisolated func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await MainActor.run { handle(event) }
    }

    private func handle(_ event: CKSyncEngine.Event) {
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                state.engineState = data
                sidecarStore.save(state)
            }
        case .accountChange:
            // Re-check on next start; keep local data untouched meanwhile.
            if engine != nil { availability = .unavailable("iCloud is not available on this device. Sign in to iCloud to sync your lists.") }
        case .fetchedRecordZoneChanges(let changes):
            applyFetched(changes)
        case .sentRecordZoneChanges(let sent):
            for id in sent.deletedRecordIDs {
                pendingDeleteNames.remove(id.recordName)
            }
        default:
            break
        }
    }

    // MARK: Send

    private func makeSendBatch() -> CKSyncEngine.RecordZoneChangeBatch? {
        let context = modelContainer.mainContext
        let items = (try? context.fetch(FetchDescriptor<GroceryItem>())) ?? []
        let memberships = (try? context.fetch(FetchDescriptor<GroceryMembership>())) ?? []
        let lists = (try? context.fetch(FetchDescriptor<GroceryList>())) ?? []

        let now = SyncStamp(date: Date(), device: state.deviceID)
        let plan = SyncPlanner.planSend(
            items: items.map { syncItem(from: $0) },
            memberships: memberships.filter { !$0.isDeleted && $0.item != nil }.map {
                SyncMembership(itemID: $0.item!.id, listID: $0.listID, position: $0.position)
            },
            lists: lists.map { SyncList(id: $0.id, ownerRawValue: $0.storeID) },
            zones: zonePlan, last: state, now: now)
        guard !plan.isEmpty else { return CKSyncEngine.RecordZoneChangeBatch() }

        state = plan.newState
        sidecarStore.save(state)
        for deletion in plan.deletions { pendingDeleteNames.insert(deletion.name) }

        var records: [CKRecord] = []
        for (item, zone) in plan.items {
            records.append(SyncRecordCoder.record(for: item, in: zone.zoneID))
        }
        for (membership, zone) in plan.memberships {
            records.append(SyncRecordCoder.record(for: membership, in: zone.zoneID))
        }
        for (list, zone) in plan.lists {
            records.append(SyncRecordCoder.record(for: list, in: zone.zoneID))
        }
        let deletions = plan.deletions.map {
            CKRecord.ID(recordName: $0.name, zoneID: $0.zone.zoneID)
        }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: records, recordIDsToDelete: deletions, atomicByZone: true)
    }

    private func desiredZoneIDs() -> [CKRecordZone.ID] {
        let context = modelContainer.mainContext
        var zones = Set<SyncZone>()
        if let lists = try? context.fetch(FetchDescriptor<GroceryList>()) {
            for list in lists { zones.insert(zonePlan.zone(forList: list.id)) }
        }
        for synced in state.items.values { if let zone = synced.zone { zones.insert(zone) } }
        for synced in state.memberships.values { if let zone = synced.zone { zones.insert(zone) } }
        return zones.map(\.zoneID)
    }

    // MARK: Fetch apply

    private func applyFetched(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        let context = modelContainer.mainContext
        var changed = false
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
                if let remote = SyncRecordCoder.list(from: record) {
                    if ensureList(remote, context: context) { changed = true }
                    state.lists[remote.id.uuidString] = SyncedList(id: remote.id, ownerRawValue: remote.ownerRawValue,
                                                        zoneName: zone.name, ownerName: zone.ownerName)
                }
            case nil:
                continue
            }
        }
        for deletion in changes.deletions {
            let recordID = deletion.recordID
            guard let zone = SyncZone(zoneID: recordID.zoneID) else { continue }
            switch SyncRecordName.parse(recordID.recordName) {
            case .item(let id):
                if let item = fetchItem(id, context: context) {
                    context.delete(item)
                    changed = true
                }
                state.items.removeValue(forKey: id.uuidString)
                state.memberships = state.memberships.filter { $0.value.itemID != id }
            case .membership(let itemID, let listID):
                deleteMembership(itemID: itemID, listID: listID, context: context)
                state.memberships.removeValue(forKey: "\(itemID.uuidString)/\(listID.uuidString)")
                changed = true
            case .list(let id):
                // Store lists are permanent; a list-record delete only
                // cleans the sidecar, never local rows.
                state.lists.removeValue(forKey: id.uuidString)
            case nil:
                continue
            }
            _ = zone
        }
        if changed {
            try? context.save()
        }
        sidecarStore.save(state)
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

        // Memberships that arrived before this item now apply.
        for membership in state.drainPending(forItem: merged.id) {
            _ = applyMembership(membership, zone: zone, context: context)
        }
        return true
    }

    private func applyMembership(_ remote: SyncMembership, zone: SyncZone, context: ModelContext) -> Bool {
        guard let item = fetchItem(remote.itemID, context: context) else {
            state.buffer(remote, in: zone)
            sidecarStore.save(state)
            return false
        }
        let localRow = item.membership(in: remote.listID)
        let local = localRow.map {
            SyncMembership(itemID: remote.itemID, listID: remote.listID, position: $0.position,
                           positionStamp: state.memberships["\(remote.itemID.uuidString)/\(remote.listID.uuidString)"]?.stamp ?? .unknown)
        }
        let merged = SyncPlanner.applyingRemoteMembership(remote, local: local, zone: zone, into: &state)
        if let localRow {
            localRow.position = merged.position
        } else {
            context.insert(GroceryMembership(item: item, listID: merged.listID, position: merged.position))
        }
        ShoppingLists.normalizeLegacyMirror(item)
        enableStore(forListID: merged.listID)
        return true
    }

    private func ensureList(_ remote: SyncList, context: ModelContext) -> Bool {
        let listID = remote.id
        let existing = (try? context.fetch(FetchDescriptor<GroceryList>(
            predicate: #Predicate { $0.id == listID })))?.first
        if existing == nil {
            context.insert(GroceryList(id: remote.id, storeID: remote.ownerRawValue))
            return true
        }
        return false
    }

    private func deleteMembership(itemID: UUID, listID: UUID, context: ModelContext) {
        guard let item = fetchItem(itemID, context: context),
              let row = item.membership(in: listID) else { return }
        context.delete(row)
        ShoppingLists.normalizeLegacyMirror(item)
    }

    // Synced rows for a store that is off here turn it on (plan.md): the
    // store-disable rule must never hide synced rows.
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
