import Foundation

// The sync sidecar: everything CloudKit needs that is not in the SwiftData
// store. Per-field change stamps, the last synced state of every record, the
// zone each record was last sent to, memberships that arrived before their
// item, and the CKSyncEngine state blob. Lives in one JSON file beside the
// store in the App Group container, so own-device sync needs no schema
// change (plan.md, "iCloud sync and list sharing").

struct SyncedItem: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var searchTerm: String
    var quantityAmount: Double?
    var quantityUnit: String?
    var statusRawValue: String
    var originStoreID: String?
    var stamps: [String: SyncStamp] = [:]
    // The zone the record was last handed to the engine ("list-<id>" etc).
    var zoneName: String = ""
    var ownerName: String = ""

    var zone: SyncZone? { SyncZone.kind(named: zoneName).map { SyncZone($0, ownerName: ownerName) } }

    func asSyncItem(id: UUID) -> SyncItem {
        var stamps: [SyncItem.Field: SyncStamp] = [:]
        for (key, stamp) in self.stamps {
            if let field = SyncItem.Field(rawValue: key) { stamps[field] = stamp }
        }
        return SyncItem(id: id, name: name, searchTerm: searchTerm,
                        quantityAmount: quantityAmount, quantityUnit: quantityUnit,
                        status: GroceryStatus(rawValue: statusRawValue) ?? .pending,
                        originStoreID: originStoreID, stamps: stamps)
    }

    init(item: SyncItem, zone: SyncZone) {
        id = item.id
        name = item.name; searchTerm = item.searchTerm
        quantityAmount = item.quantityAmount; quantityUnit = item.quantityUnit
        statusRawValue = item.status.rawValue; originStoreID = item.originStoreID
        stamps = Dictionary(uniqueKeysWithValues: item.stamps.map { ($0.key.rawValue, $0.value) })
        zoneName = zone.name; ownerName = zone.ownerName
    }
}

struct SyncedMembership: Codable, Equatable, Sendable {
    var itemID: UUID
    var listID: UUID
    var position: Int
    var stamp: SyncStamp
    var zoneName: String = ""
    var ownerName: String = ""

    var zone: SyncZone? { SyncZone.kind(named: zoneName).map { SyncZone($0, ownerName: ownerName) } }
    var key: String { "\(itemID.uuidString)/\(listID.uuidString)" }
    var asSyncMembership: SyncMembership {
        SyncMembership(itemID: itemID, listID: listID, position: position, positionStamp: stamp)
    }

    init(membership: SyncMembership, zone: SyncZone) {
        itemID = membership.itemID; listID = membership.listID
        position = membership.position; stamp = membership.positionStamp
        zoneName = zone.name; ownerName = zone.ownerName
    }
}

struct SyncedList: Codable, Equatable, Sendable {
    var id: UUID
    var ownerRawValue: String
    var zoneName: String = ""
    var ownerName: String = ""

    var zone: SyncZone? { SyncZone.kind(named: zoneName).map { SyncZone($0, ownerName: ownerName) } }
}

// Which zone a local list's records live in, and under which list ID
// (separate shared lists use the owner's permanent ID in the zone, an
// alias locally). Absent means the list's own private list zone.
struct SyncZoneAssignment: Codable, Equatable, Sendable {
    var localListID: UUID
    var remoteListID: UUID
    var zoneName: String
    var ownerName: String
    var sharedByName: String?

    var zone: SyncZone? { SyncZone.kind(named: zoneName).map { SyncZone($0, ownerName: ownerName) } }
}

// A list record fetched from someone else's share group before the person
// has chosen how to join it (acceptance sheet, step 4).
struct PendingSharedList: Codable, Equatable, Sendable {
    var remoteListID: UUID
    var ownerRawValue: String
    var zoneName: String
    var ownerName: String
    // Display name for the person who shared it, when known.
    var sharedByName: String?

    var zone: SyncZone? { SyncZone.kind(named: zoneName).map { SyncZone($0, ownerName: ownerName) } }
}

struct SyncSidecarState: Codable, Equatable, Sendable {
    var deviceID: String = ""
    var items: [String: SyncedItem] = [:]
    var memberships: [String: SyncedMembership] = [:]
    var lists: [String: SyncedList] = [:]
    // Remote memberships whose item has not arrived yet; applied when it does.
    var pendingMemberships: [SyncedMembership] = []
    var engineState: Data?
    // Shared-database engine state (separate from the private engine's).
    var sharedEngineState: Data?
    // Local list ID (uuidString) → zone assignment for shared lists.
    var zoneAssignments: [String: SyncZoneAssignment] = [:]
    // Foreign share-group lists awaiting the acceptance choice, keyed by
    // remote list ID (uuidString).
    var pendingLists: [String: PendingSharedList] = [:]
    // Share-group zones accepted for fetching before any list is joined.
    var pendingGroupZones: [String] = []

    func assignment(forLocalList id: UUID) -> SyncZoneAssignment? {
        zoneAssignments[id.uuidString]
    }

    func assignment(forRemoteList id: UUID) -> SyncZoneAssignment? {
        zoneAssignments.values.first { $0.remoteListID == id }
    }

    // Local lists an item may not join because it already belongs to a
    // different share group (plan.md: an item cannot span two groups).
    // Private lists and lists in the item's own group stay allowed; an
    // item with no group may join any one group.
    func blockedLocalListIDs(forItemOn listIDs: [UUID], candidates: [UUID]) -> Set<UUID> {
        let groups = Set(listIDs.compactMap { assignment(forLocalList: $0)?.zone })
        if groups.isEmpty { return [] }
        if groups.count > 1 {
            return Set(candidates.filter { assignment(forLocalList: $0) != nil })
        }
        let own = groups.first
        return Set(candidates.filter { candidate in
            guard let zone = assignment(forLocalList: candidate)?.zone else { return false }
            return zone != own
        })
    }

    // The planner-facing zone plan: keyed by remote list ID, because
    // records in a zone always carry the owner's permanent list ID.
    func zonePlan() -> SyncZonePlan {
        var plan = SyncZonePlan()
        for assignment in zoneAssignments.values {
            if let zone = assignment.zone { plan.sharedLists[assignment.remoteListID] = zone }
        }
        return plan
    }

    mutating func buffer(_ membership: SyncMembership, in zone: SyncZone) {
        let entry = SyncedMembership(membership: membership, zone: zone)
        pendingMemberships.removeAll { $0.key == entry.key }
        pendingMemberships.append(entry)
    }

    mutating func drainPending(forItem itemID: UUID) -> [SyncMembership] {
        let drained = pendingMemberships.filter { $0.itemID == itemID }
        pendingMemberships.removeAll { $0.itemID == itemID }
        return drained.map(\.asSyncMembership)
    }
}

// One record to delete on the server, identified without CloudKit types so
// the planner stays offline-testable.
struct SyncRecordRef: Hashable, Sendable {
    var type: String
    var name: String
    var zone: SyncZone
}

struct SyncSendPlan: Sendable {
    var items: [(item: SyncItem, zone: SyncZone)] = []
    var memberships: [(membership: SyncMembership, zone: SyncZone)] = []
    var lists: [(list: SyncList, zone: SyncZone)] = []
    var deletions: [SyncRecordRef] = []
    // The state to persist once these records are handed to the engine
    // (the engine owns retry/persistence of what it was given).
    var newState: SyncSidecarState = SyncSidecarState()
    var isEmpty: Bool { items.isEmpty && memberships.isEmpty && lists.isEmpty && deletions.isEmpty }
}

enum SyncPlanner {
    // Diff local state against the last synced state. A new or changed
    // record is stamped now (per field, for items) and sent; a record whose
    // zone changed is sent to the new zone and deleted from the old one;
    // records that vanished locally are deleted. `now` is one stamp for the
    // whole batch so every device orders the batch identically.
    static func planSend(items: [SyncItem], memberships: [SyncMembership], lists: [SyncList],
                         zones: SyncZonePlan, last: SyncSidecarState, now: SyncStamp) -> SyncSendPlan {
        var plan = SyncSendPlan()
        var state = SyncSidecarState(deviceID: last.deviceID, pendingMemberships: last.pendingMemberships,
                                     engineState: last.engineState, sharedEngineState: last.sharedEngineState,
                                     zoneAssignments: last.zoneAssignments, pendingLists: last.pendingLists,
                                     pendingGroupZones: last.pendingGroupZones)
        var listsByItem: [UUID: [UUID]] = [:]
        for membership in memberships { listsByItem[membership.itemID, default: []].append(membership.listID) }

        var presentItems = Set<UUID>()
        for var item in items {
            guard let zone = zones.zone(forItemOn: listsByItem[item.id] ?? []) else { continue }
            presentItems.insert(item.id)
            let previous = last.items[item.id.uuidString]
            // Rebuild typed stamps from the stored raw-key form.
            if let previous {
                var typed: [SyncItem.Field: SyncStamp] = [:]
                for (key, stamp) in previous.stamps {
                    if let field = SyncItem.Field(rawValue: key) { typed[field] = stamp }
                }
                item.stamps = typed
            }
            item.stampChanges(since: previous?.asSyncItem(id: item.id), at: now)
            let synced = SyncedItem(item: item, zone: zone)
            state.items[item.id.uuidString] = synced
            let moved = previous.map { $0.zoneName != zone.name || $0.ownerName != zone.ownerName } ?? true
            if previous == nil || moved
                || previous?.name != synced.name || previous?.searchTerm != synced.searchTerm
                || previous?.quantityAmount != synced.quantityAmount || previous?.quantityUnit != synced.quantityUnit
                || previous?.statusRawValue != synced.statusRawValue || previous?.originStoreID != synced.originStoreID {
                plan.items.append((item, zone))
                if let previous, moved, let oldZone = previous.zone {
                    plan.deletions.append(SyncRecordRef(type: SyncRecordType.item,
                                                       name: SyncRecordName.item(item.id), zone: oldZone))
                }
            }
        }
        for old in last.items.values where !presentItems.contains(old.id) {
            if let zone = old.zone {
                plan.deletions.append(SyncRecordRef(type: SyncRecordType.item,
                                                   name: SyncRecordName.item(old.id), zone: zone))
            }
        }

        var presentMemberships = Set<String>()
        for membership in memberships {
            let entry0 = SyncedMembership(membership: membership, zone: zones.zone(forList: membership.listID))
            presentMemberships.insert(entry0.key)
            let previous = last.memberships[entry0.key]
            var stamped = membership
            stamped.positionStamp = (previous?.position == membership.position) ? (previous?.stamp ?? now) : now
            let entry = SyncedMembership(membership: stamped, zone: zones.zone(forList: membership.listID))
            state.memberships[entry.key] = entry
            let moved = previous.map { $0.zoneName != entry.zoneName || $0.ownerName != entry.ownerName } ?? true
            if previous == nil || moved || previous?.position != stamped.position {
                plan.memberships.append((stamped, entry.zone ?? zones.zone(forList: membership.listID)))
                if let previous, moved, let oldZone = previous.zone {
                    plan.deletions.append(SyncRecordRef(type: SyncRecordType.membership,
                        name: SyncRecordName.membership(item: membership.itemID, list: membership.listID), zone: oldZone))
                }
            }
        }
        for (key, old) in last.memberships where !presentMemberships.contains(key) {
            if let zone = old.zone {
                plan.deletions.append(SyncRecordRef(type: SyncRecordType.membership,
                    name: SyncRecordName.membership(item: old.itemID, list: old.listID), zone: zone))
            }
        }

        var presentLists = Set<UUID>()
        for list in lists {
            let zone = zones.zone(forList: list.id)
            presentLists.insert(list.id)
            let synced = SyncedList(id: list.id, ownerRawValue: list.ownerRawValue, zoneName: zone.name, ownerName: zone.ownerName)
            state.lists[list.id.uuidString] = synced
            let previous = last.lists[list.id.uuidString]
            let moved = previous.map { $0.zoneName != zone.name || $0.ownerName != zone.ownerName } ?? true
            if previous == nil || moved || previous?.ownerRawValue != list.ownerRawValue {
                plan.lists.append((list, zone))
                if let previous, moved, let oldZone = previous.zone {
                    plan.deletions.append(SyncRecordRef(type: SyncRecordType.list,
                                                       name: SyncRecordName.list(list.id), zone: oldZone))
                }
            }
        }
        for old in last.lists.values where !presentLists.contains(old.id) {
            if let zone = old.zone {
                plan.deletions.append(SyncRecordRef(type: SyncRecordType.list,
                                                   name: SyncRecordName.list(old.id), zone: zone))
            }
        }

        plan.newState = state
        return plan
    }

    // Merge a fetched item into the sidecar. Returns the merged value to
    // write locally, or nil when a pending local delete wins. The caller
    // supplies the local copy (from SwiftData plus its stored stamps).
    static func applyingRemoteItem(_ remote: SyncItem, local: SyncItem?, pendingDeletes: Set<String>,
                                   zone: SyncZone, into state: inout SyncSidecarState) -> SyncItem? {
        guard SyncMerge.appliesIncomingUpdate(to: SyncRecordName.item(remote.id), pendingDeletes: pendingDeletes) else { return nil }
        let merged: SyncItem
        if let local {
            let outcome = SyncMerge.item(local: local, remote: remote)
            merged = outcome.merged
            if outcome.needsUpload {
                // Local fields won; they go back up on the next send because
                // the stored state below keeps the merged stamps/values.
            }
        } else {
            merged = remote
        }
        state.items[merged.id.uuidString] = SyncedItem(item: merged, zone: zone)
        return merged
    }

    // Merge a fetched membership. Returns the merged value to write locally
    // (the caller buffers it instead when the item is not known yet).
    static func applyingRemoteMembership(_ remote: SyncMembership, local: SyncMembership?,
                                         zone: SyncZone, into state: inout SyncSidecarState) -> SyncMembership {
        let merged: SyncMembership
        if let local {
            merged = SyncMerge.membership(local: local, remote: remote).merged
        } else {
            merged = remote
        }
        state.memberships[merged.itemID.uuidString + "/" + merged.listID.uuidString] =
            SyncedMembership(membership: merged, zone: zone)
        return merged
    }
}

// Atomic JSON persistence for the sidecar, beside the store.
struct SyncSidecarStore: Sendable {
    let fileURL: URL

    func load() -> SyncSidecarState {
        guard let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(SyncSidecarState.self, from: data) else {
            return SyncSidecarState()
        }
        return state
    }

    func save(_ state: SyncSidecarState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    func clear() { try? FileManager.default.removeItem(at: fileURL) }
}
