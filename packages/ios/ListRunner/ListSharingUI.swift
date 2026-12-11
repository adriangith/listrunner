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
        controller.availablePermissions = [.allowPrivateOnly, .allowReadOnly, .allowReadWrite]
        return controller
    }

    func updateUIViewController(_ controller: UICloudSharingController, context: Context) {}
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
