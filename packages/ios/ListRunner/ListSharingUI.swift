import CloudKit
import SwiftData
import SwiftUI
import UIKit

// Sharing UI (step 4): the system collaboration controller for a share
// group zone, and the acceptance sheet shown when someone shares a list
// with this person. Behind SyncFeature via the coordinator: with the
// switch off nothing here is presented.

struct CloudSharingView: UIViewControllerRepresentable {
    let share: CKShare
    let container: CKContainer

    func makeUIViewController(context: Context) -> UICloudSharingController {
        let controller = UICloudSharingController(share: share, container: container)
        controller.availablePermissions = [.allowReadOnly, .allowReadWrite]
        return controller
    }

    func updateUIViewController(_ controller: UICloudSharingController, context: Context) {}
}

enum ShareDialogState {
    case unshared
    case ownGroup
    case foreignGroup
}

extension View {
    // Share creation dialogs + system controller sheet (step 4), kept out
    // of GroceryListScreen's body so its type-check burden stays bounded.
    // Step 6 adds Stop Sharing (owner) / Leave (participant) actions.
    func listSharingDialogs(
        isOptionsPresented: Binding<Bool>,
        listTitle: String,
        state: ShareDialogState,
        groups: [SyncZone],
        message: String?,
        onManage: @escaping () -> Void,
        onStopSharing: @escaping () -> Void,
        onLeave: @escaping () -> Void,
        onNewGroup: @escaping () -> Void,
        onExistingGroup: @escaping (SyncZone) -> Void,
        copyWarningCount: Binding<Int?>,
        onCopyConfirm: @escaping () -> Void,
        shareData: Binding<ShareControllerData?>
    ) -> some View {
        self
            .confirmationDialog("Share \(listTitle) List", isPresented: isOptionsPresented, titleVisibility: .visible) {
                switch state {
                case .ownGroup:
                    Button("Manage Sharing…", action: onManage)
                    Button("Stop Sharing This List", role: .destructive, action: onStopSharing)
                case .foreignGroup:
                    Button("Leave Shared List", role: .destructive, action: onLeave)
                case .unshared:
                    ForEach(groups, id: \.name) { group in
                        Button("Share with Same People") { onExistingGroup(group) }
                    }
                    Button("Share with New People…", action: onNewGroup)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if let message { Text(message) }
            }
            .alert("Copy Items?", isPresented: Binding(
                get: { copyWarningCount.wrappedValue != nil },
                set: { if !$0 { copyWarningCount.wrappedValue = nil } })) {
                Button("Copy and Share", action: onCopyConfirm)
                Button("Cancel", role: .cancel) { copyWarningCount.wrappedValue = nil }
            } message: {
                if let count = copyWarningCount.wrappedValue {
                    Text("\(count) item\(count == 1 ? "" : "s") on this list \(count == 1 ? "is" : "are") also on lists shared with other people. They will be copied, and changes to one copy won’t show on the other.")
                }
            }
            .sheet(item: shareData) { data in
                CloudSharingView(share: data.share, container: data.container)
                    .ignoresSafeArea()
            }
    }
}

// Identifiable wrapper so the system sharing controller can be a sheet.
struct ShareControllerData: Identifiable {
    let id = UUID()
    let share: CKShare
    let container: CKContainer
}

// Hosts the acceptance sheet: presents the first pending choice from the
// coordinator. "Later" hides it for this session only.
struct ShareAcceptanceHost: View {
    @ObservedObject var coordinator: CloudSyncCoordinator

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(item: Binding(
                get: { coordinator.pendingAcceptances.first },
                set: { newValue in
                    if newValue == nil, let first = coordinator.pendingAcceptances.first {
                        coordinator.dismissAcceptance(first)
                    }
                })) { request in
                ShareAcceptanceSheet(request: request, coordinator: coordinator)
                    .interactiveDismissDisabled()
            }
    }
}

private struct ShareAcceptanceSheet: View {
    let request: ShareAcceptanceRequest
    let coordinator: CloudSyncCoordinator
    @Environment(\.dismiss) private var dismiss
    @Query private var allItems: [GroceryItem]

    private var mergeAvailable: Bool {
        guard let base = request.baseStore else { return false }
        return StoreDefinition.load(base).isAvailableForShopping
    }

    private var ownItemCount: Int {
        guard let base = request.baseStore else { return 0 }
        return allItems.filter { $0.listIDs.contains(base.listID) }.count
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(request.sharedByText) shared their \(request.listTitle) list")
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier("share-acceptance-title")
                if mergeAvailable {
                    Button {
                        coordinator.joinSharedList(request, mode: .merge)
                        dismiss()
                    } label: {
                        Label("Use as My \(request.listTitle) List", systemImage: "arrow.right.circle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("share-accept-merge")
                    Text(ownItemCount > 0
                        ? "Your \(ownItemCount) \(request.listTitle) item\(ownItemCount == 1 ? "" : "s") will join this list. Nothing is merged away or deleted."
                        : "This becomes your \(request.listTitle) list.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    coordinator.joinSharedList(request, mode: .separate)
                    dismiss()
                } label: {
                    Label("Add as Separate List", systemImage: "plus.rectangle.on.rectangle")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("share-accept-separate")
                Text("It appears as “\(request.listTitle) · \(request.sharedByText)” alongside your own lists. It uses \(request.listTitle)’s website and this device’s \(request.listTitle) session.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("Later") {
                    coordinator.dismissAcceptance(request)
                    dismiss()
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("share-accept-later")
            }
            .padding(20)
            .navigationTitle("Shared List")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}
