import Foundation

// Offline checks for the sync sidecar planner and feature switch
// (delivery step 3). No iCloud account or network. Compiled with -D DEBUG
// by run-sync-tests.sh, so SyncFeature.available is true here; the Release
// gate is checked by source (releaseEnabled == false) via the build.
@main
struct SyncSidecarTests {
    static func main() {
        var checks = 0
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            precondition(value(), message)
            checks += 1
        }

        let suite = "SyncSidecarTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Feature switch: default on where available, stored value wins,
        // clearing the preference restores the default.
        check(SyncFeature.available, "DEBUG builds may turn sync on")
        check(!SyncFeature.releaseEnabled, "Release stays off until step 7 flips releaseEnabled")
        check(SyncFeature.isOn(in: defaults), "sync defaults on where available")
        SyncFeature.setOn(false, in: defaults)
        check(!SyncFeature.isOn(in: defaults), "stored off wins")
        SyncFeature.setOn(true, in: defaults)
        check(SyncFeature.isOn(in: defaults), "stored on wins")
        defaults.removeObject(forKey: SyncFeature.preferenceKey)
        check(SyncFeature.isOn(in: defaults), "cleared preference returns to the default")

        let coles = StoreID.coles.listID, woolworths = StoreID.woolworths.listID
        let itemID = UUID()
        let t0 = SyncStamp(date: Date(timeIntervalSince1970: 1_700_000_000), device: "device-a")
        let t1 = SyncStamp(date: Date(timeIntervalSince1970: 1_700_000_100), device: "device-a")
        var item = SyncItem(id: itemID, name: "Milk", searchTerm: "Milk",
                            quantityAmount: 2, quantityUnit: "L", status: .pending, originStoreID: nil)
        let membership = SyncMembership(itemID: itemID, listID: coles, position: 3)
        let list = SyncList(id: coles, ownerRawValue: "coles")
        let zones = SyncZonePlan()

        // First send: everything upserts, stamps are set, state advances.
        let first = SyncPlanner.planSend(items: [item], memberships: [membership], lists: [list],
                                         zones: zones, last: SyncSidecarState(), now: t0)
        check(first.items.count == 1 && first.memberships.count == 1 && first.lists.count == 1 && first.deletions.isEmpty,
              "first send upserts item, membership and list")
        check(first.newState.items[itemID.uuidString]?.stamps["name"] == t0 && first.newState.items[itemID.uuidString]?.stamps["quantity"] == t0,
              "new item stamps every field")
        check(first.items[0].zone == SyncZone(.list(coles)) && first.memberships[0].zone == SyncZone(.list(coles)),
              "private records live in the list zone")
        check(first.newState.memberships["\(itemID.uuidString)/\(coles.uuidString)"]?.stamp == t0,
              "new membership is stamped")

        // No changes: empty plan.
        let second = SyncPlanner.planSend(items: [first.items[0].item], memberships: [membership], lists: [list],
                                          zones: zones, last: first.newState, now: t1)
        check(second.isEmpty, "unchanged local state sends nothing")

        // Rename only: name stamp moves, quantity stamp stays.
        var renamed = first.items[0].item
        renamed.name = "Oat Milk"
        let third = SyncPlanner.planSend(items: [renamed], memberships: [membership], lists: [list],
                                         zones: zones, last: first.newState, now: t1)
        check(third.items.count == 1 && third.items[0].item.stamps[.name] == t1
              && third.items[0].item.stamps[.quantity] == t0 && third.items[0].item.stamps[.status] == t0,
              "only the changed field is re-stamped")

        // Quantity amount+unit move together under one stamp.
        var requantified = renamed
        requantified.quantityAmount = 3
        let fourth = SyncPlanner.planSend(items: [requantified], memberships: [membership], lists: [list],
                                          zones: zones, last: third.newState, now: t1)
        check(fourth.items.count == 1 && fourth.items[0].item.stamps[.quantity] == t1,
              "quantity amount and unit share one stamp")

        // Reorder: membership position stamp moves, item untouched.
        var moved = membership
        moved.position = 0
        let fifth = SyncPlanner.planSend(items: [requantified], memberships: [moved], lists: [list],
                                         zones: zones, last: fourth.newState, now: t1)
        check(fifth.items.isEmpty && fifth.memberships.count == 1
              && fifth.newState.memberships[moved.itemID.uuidString + "/" + coles.uuidString]?.stamp == t1,
              "reorder re-stamps only the membership")

        // Second list + shared item: item stays in its first list's zone.
        let woolworthsMembership = SyncMembership(itemID: itemID, listID: woolworths, position: 1)
        let sixth = SyncPlanner.planSend(items: [requantified], memberships: [moved, woolworthsMembership],
                                         lists: [list, SyncList(id: woolworths, ownerRawValue: "woolworths")],
                                         zones: zones, last: fifth.newState, now: t0)
        check(sixth.items.isEmpty && sixth.memberships.count == 1 && sixth.lists.count == 1,
              "adding a second membership sends only the new records")

        // Remove one membership: exactly one deletion, item survives.
        let seventh = SyncPlanner.planSend(items: [requantified], memberships: [moved],
                                           lists: [list, SyncList(id: woolworths, ownerRawValue: "woolworths")],
                                           zones: zones, last: sixth.newState, now: t1)
        check(seventh.items.isEmpty && seventh.deletions.count == 1
              && seventh.deletions[0].name == SyncRecordName.membership(item: itemID, list: woolworths),
              "removing a membership deletes only that record")

        // Delete the item: item and remaining membership deletions.
        let eighth = SyncPlanner.planSend(items: [], memberships: [], lists: [list],
                                          zones: zones, last: seventh.newState, now: t1)
        check(eighth.deletions.contains { $0.name == SyncRecordName.item(itemID) }
              && eighth.deletions.contains { $0.name == SyncRecordName.membership(item: itemID, list: coles) },
              "deleting an item deletes its records")

        // Zone move (list joins a share group): upsert in the new zone,
        // delete from the old zone, same record names.
        let group = SyncZone(.group(UUID()))
        var groupZones = SyncZonePlan()
        groupZones.sharedLists[coles] = group
        let ninth = SyncPlanner.planSend(items: [requantified], memberships: [moved], lists: [list],
                                         zones: groupZones, last: fifth.newState, now: t0)
        check(ninth.items.count == 1 && ninth.items[0].zone == group
              && ninth.deletions.contains { $0.name == SyncRecordName.item(itemID) && $0.zone == SyncZone(.list(coles)) },
              "moving zones re-creates records in the new zone and deletes the old")

        // Remote apply: later stamp wins per field; pending delete wins over edit.
        var state = SyncSidecarState()
        var remote = requantified
        remote.name = "Remote Milk"
        remote.stamps[.name] = SyncStamp(date: t1.date.addingTimeInterval(10), device: "device-b")
        let applied = SyncPlanner.applyingRemoteItem(remote, local: requantified, pendingDeletes: [],
                                                     zone: SyncZone(.list(coles)), into: &state)
        check(applied?.name == "Remote Milk" && applied?.quantityAmount == 3,
              "remote rename wins, local quantity kept")
        check(state.items[itemID.uuidString]?.name == "Remote Milk", "sidecar records the merged state")
        let blocked = SyncPlanner.applyingRemoteItem(remote, local: requantified,
                                                     pendingDeletes: [SyncRecordName.item(itemID)],
                                                     zone: SyncZone(.list(coles)), into: &state)
        check(blocked == nil, "a pending local delete ignores incoming edits")

        // Pending memberships buffer until their item arrives.
        var pendingState = SyncSidecarState()
        pendingState.buffer(woolworthsMembership, in: SyncZone(.list(woolworths)))
        check(pendingState.drainPending(forItem: UUID()).isEmpty, "other items do not drain pending memberships")
        check(pendingState.drainPending(forItem: itemID) == [woolworthsMembership], "pending membership drains for its item")
        check(pendingState.drainPending(forItem: itemID).isEmpty, "drained memberships do not repeat")

        // Zone assignments (step 4): a separate shared list maps its local
        // alias to the owner's permanent ID in the group zone, and the
        // planner-facing plan is keyed by the remote ID.
        let alias = SyncListAlias.localID(forRemoteList: coles, in: group)
        var assigned = SyncSidecarState()
        assigned.zoneAssignments[alias.uuidString] = SyncZoneAssignment(
            localListID: alias, remoteListID: coles, zoneName: group.name, ownerName: group.ownerName)
        check(assigned.assignment(forLocalList: alias)?.remoteListID == coles
              && assigned.assignment(forRemoteList: coles)?.localListID == alias
              && assigned.zonePlan().zone(forList: coles) == group,
              "assignments map alias to remote ID and zone for the planner")
        assigned.pendingLists[coles.uuidString] = PendingSharedList(
            remoteListID: coles, ownerRawValue: "coles", zoneName: group.name,
            ownerName: group.ownerName, sharedByName: "Sam")
        check(assigned.pendingLists[coles.uuidString]?.sharedByName == "Sam",
              "pending shared lists keep who shared them for the acceptance sheet")

        // Step 5 Lists… restrictions: an item in one share group cannot
        // join lists in another group; private lists and its own group
        // stay allowed; an ungrouped item may join any one group.
        let otherGroup = SyncZone(.group(UUID()), ownerName: "_pat")
        let aliasB = SyncListAlias.localID(forRemoteList: woolworths, in: otherGroup)
        assigned.zoneAssignments[aliasB.uuidString] = SyncZoneAssignment(
            localListID: aliasB, remoteListID: woolworths, zoneName: otherGroup.name, ownerName: otherGroup.ownerName)
        let ownShared = StoreID.bunnings.listID
        assigned.zoneAssignments[ownShared.uuidString] = SyncZoneAssignment(
            localListID: ownShared, remoteListID: ownShared, zoneName: group.name, ownerName: group.ownerName)
        check(assigned.blockedLocalListIDs(forItemOn: [alias], candidates: [alias, aliasB, woolworths, coles]) == [aliasB],
              "item on Sam's separate list is blocked only from other groups' lists")
        check(assigned.blockedLocalListIDs(forItemOn: [coles], candidates: [alias, aliasB, woolworths]).isEmpty,
              "an ungrouped item may join any one group")
        check(assigned.blockedLocalListIDs(forItemOn: [alias, ownShared], candidates: [aliasB, coles]) == [aliasB],
              "private lists stay allowed beside one share group")
        check(assigned.blockedLocalListIDs(forItemOn: [alias, aliasB], candidates: [alias, aliasB, coles]) == [alias, aliasB],
              "an item spanning two groups is blocked from every grouped list")

        // Sidecar file round-trips through disk.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncSidecarTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SyncSidecarStore(fileURL: url)
        store.save(state)
        check(store.load() == state, "sidecar state round-trips through its JSON file")
        store.clear()
        check(store.load() == SyncSidecarState(), "cleared sidecar loads empty")

        item.stamps = [:]
        print("PASS: \(checks) sync sidecar checks")
    }
}
