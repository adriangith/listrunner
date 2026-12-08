import SwiftData
import SwiftUI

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
    @StateObject private var reminders = PaprikaReminders()

    var body: some Scene {
        WindowGroup {
            Group {
                if let container = storage.container {
                    ShoppingRootScreen(diagnostics: storage.diagnostics, paprikaReminders: reminders)
                        .modelContainer(container)
                        .environment(\.saveShoppingContext, storage.save)
                        .task { refreshWidgetChanges() }
                } else {
                    LocalDataRecoveryScreen(storage: storage)
                }
            }
            .modifier(AppAppearance(defaults: storage.defaults))
            .defaultAppStorage(storage.defaults)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { refreshWidgetChanges() }
            }
        }
    }

    private func refreshWidgetChanges() {
        do {
            try storage.refreshWidgetChanges()
            try storage.applyWidgetReminderWritebacks(using: reminders)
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
