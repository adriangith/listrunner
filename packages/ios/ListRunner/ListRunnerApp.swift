import CloudKit
import SwiftData
import SwiftUI
import notify

private struct LocalShoppingStorageKey: EnvironmentKey {
    static let defaultValue: @MainActor (ModelContext) throws -> Void = { try $0.save() }
}

extension EnvironmentValues {
    var saveShoppingContext: @MainActor (ModelContext) throws -> Void {
        get { self[LocalShoppingStorageKey.self] }
        set { self[LocalShoppingStorageKey.self] = newValue }
    }
}

@main
struct ListRunnerApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var storage = LocalDataController.forApp()
    // The shared instance Siri's intents use, so its import-in-progress
    // guard and Reminders write-back queue are this scene's, not a copy's.
    @StateObject private var reminders = PaprikaReminders.shared
    @StateObject private var widgetNavigation = WidgetNavigation.shared
    @State private var observesWidgetTicks = false

    var body: some Scene {
        WindowGroup {
            Group {
                if let container = storage.container {
                    ShoppingRootScreen(diagnostics: storage.diagnostics, paprikaReminders: reminders,
                                       widgetNavigation: widgetNavigation, publishWidgetLists: storage.publishWidgetLists,
                                       shareImports: ShareImportAccess(
                                           queue: { storage.shareQueue },
                                           publishDestinations: storage.publishShareDestinations,
                                           hasIngested: storage.hasIngestedShareImport,
                                           recordIngested: storage.recordShareImportIngested))
                        .modelContainer(container)
                        .environment(\.saveShoppingContext, storage.save)
                        .task { await observeWidgetChanges() }
                } else {
                    LocalDataRecoveryScreen(storage: storage)
                }
            }
            .modifier(AppAppearance(defaults: storage.defaults))
            .defaultAppStorage(storage.defaults)
            .onContinueUserActivity("CKShareMetadata") { activity in // NSUserActivityTypeCloudKitShareMetadata
                guard SyncFeature.available else { return }
                // The metadata travels in the activity userInfo; find it by
                // type rather than by key name (no exported key constant).
                let metadata = activity.userInfo?.values.compactMap { $0 as? CKShare.Metadata }.first
                if let metadata { storage.syncCoordinator?.acceptShare(metadata: metadata) }
            }
            .background {
                if let coordinator = storage.syncCoordinator {
                    ShareAcceptanceHost(coordinator: coordinator)
                }
            }
            .onOpenURL { url in
                if let route = ShoppingWidgetRoute(url: url) { widgetNavigation.open(route) }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                observesWidgetTicks = phase == .active
                if observesWidgetTicks { refreshWidgetChanges() }
            }
        }
    }

    private func observeWidgetChanges() async {
        let updates = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            var identifier: Int32 = 0
            let status = notify_register_dispatch(ShoppingWidgetKind.didTickNotification, &identifier, .main) { _ in
                continuation.yield()
            }
            guard status == NOTIFY_STATUS_OK else {
                continuation.finish()
                return
            }
            let token = identifier
            continuation.onTermination = { _ in notify_cancel(token) }
        }
        refreshWidgetChanges()
        for await _ in updates where observesWidgetTicks {
            refreshWidgetChanges()
        }
    }

    private func refreshWidgetChanges() {
        do {
            try storage.refreshWidgetChanges()
            for request in try storage.takeWidgetReminderWritebacks(using: reminders) {
                reminders.queueWriteback(request)
            }
        } catch SharedShoppingStoreError.busy {
            // The next activation or notification will use the persisted stamp.
        } catch {
            storage.diagnostics.record(.storage, .localOpen, reason: .storageFailure, outcome: .failed)
        }
    }
}

private struct AppAppearance: ViewModifier {
    @AppStorage private var appearance: String

    init(defaults: UserDefaults) {
        _appearance = AppStorage(wrappedValue: "system", "appearance.v1", store: defaults)
    }

    private var colorScheme: ColorScheme? {
        switch appearance {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    func body(content: Content) -> some View {
        content.preferredColorScheme(colorScheme)
    }
}
