import SwiftUI
import SwiftData

struct LocalDataRecoveryScreen: View {
    @ObservedObject var storage: LocalDataController
    @State private var confirmingReset = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "externaldrive.badge.exclamationmark").font(.largeTitle)
            Text(storage.waitingForLock ? "ListRunner is updating your lists" : "Could not load ListRunner data")
                .font(.title2.weight(.semibold))
            Text(storage.waitingForLock ? "Try again when the current widget action finishes."
                 : "Your saved data could not be opened. Retry before choosing to reset.")
                .foregroundStyle(.secondary)
            Button("Retry") { storage.open() }.buttonStyle(.borderedProminent)
            if !storage.waitingForLock {
                Button("Reset Local Data", role: .destructive) { confirmingReset = true }.buttonStyle(.bordered)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .alert("Reset Local Data?", isPresented: $confirmingReset) {
            if SyncFeature.available, FileManager.default.fileExists(atPath: storage.syncSidecarURL.path) {
                Button("Reset and Delete My iCloud Data", role: .destructive) {
                    storage.resetAfterConfirmation(deleteCloudData: true)
                }
            }
            Button("Reset Local Data", role: .destructive) { storage.resetAfterConfirmation() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This deletes all ListRunner store lists, app metadata and diagnostics only. Apple Reminders and store website data stay unchanged.")
        }
    }
}

struct SettingsScreen: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var browser: StoreBrowser
    let brand: StoreBrand
    @ObservedObject var visibility: StoreVisibilityPreferences
    @State private var confirmingReset = false
    @State private var diagnosticsNotice: String?
    @State private var choosingRegion = false
    @State private var storeDisableBlocked = false
    let onOpenStoreList: ((StoreID) -> Void)?

    private var affectedNonEmptyStores: [StoreID] {
        StoreID.allCases.filter { store in
            store.brandID == brand.id && visibility.visibleIDs.contains(store)
                && visibility.nonEmptyListIDs.contains(store.listID)
        }
    }
    private var affectedListDescription: String {
        affectedNonEmptyStores.map { store in
            let count = visibility.listItemCounts[store.listID] ?? 0
            return count == 1 ? String(localized: "1 item in \(store.displayName)")
                : String(localized: "\(count) items in \(store.displayName)")
        }.formatted(.list(type: .and))
    }

    private var configurationValid: Bool { browser.store.isConfigurationValid }

    private func supportState(_ included: Bool) -> String {
        guard configurationValid else { return "Unavailable — configuration invalid" }
        return included ? "Included" : "Not included"
    }

    private func sessionState(included: Bool, unavailable: Bool) -> String {
        guard configurationValid else { return "Unavailable" }
        guard included else { return "Not included" }
        return unavailable ? "Unavailable in this session" : "Available in this session"
    }

    var body: some View {
        Form {
            Section {
                Toggle("Enable store", isOn: Binding(
                    get: { !visibility.shoppingVisibleIDs(in: brand.regions).isEmpty },
                    set: {
                        if !visibility.setBrandVisible($0, brand: brand) { storeDisableBlocked = true }
                    }
                ))
                .accessibilityLabel("Enable \(brand.name)")
                .accessibilityIdentifier("store-visibility-\(brand.id)")
                .disabled(browser.resetPhase != .ready)
                .alert("Store can’t be disabled yet", isPresented: $storeDisableBlocked) {
                    Button("View List") {
                        if let onOpenStoreList, let affected = affectedNonEmptyStores.first {
                            onOpenStoreList(affected)
                        }
                        else { dismiss() }
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    if visibility.listLookupFailed {
                        Text("Your saved lists could not be checked. Save or retry your list changes before disabling this store. Nothing was changed.")
                    } else {
                        Text("Clear or move the saved items first: \(affectedListDescription). This includes Added and Skipped items. Nothing was changed.")
                    }
                }
                if brand.isRegional {
                    Button { choosingRegion = true } label: {
                        LabeledContent("Region", value: browser.store.id.regionalCountryCode.map { ShoppingCountry.name($0) } ?? browser.store.displayName)
                    }
                    .accessibilityLabel("Region")
                    .accessibilityValue(browser.store.id.regionalCountryCode.map { ShoppingCountry.name($0) } ?? browser.store.displayName)
                    .accessibilityIdentifier("store-region-picker-\(brand.id)")
                    .disabled(browser.resetPhase != .ready)
                }
            }
            if !configurationValid {
                Section("Store Configuration") {
                    Label("Store configuration is invalid", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("An app update is required to fix this configuration. Automatic shopping assistance is unavailable, but you can browse the store and update your ListRunner list manually.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Included Support") {
                LabeledContent("Search", value: supportState(browser.store.capabilities.search))
                LabeledContent("Cart detection", value: supportState(browser.store.capabilities.cartDetection))
                LabeledContent("Cart Undo", value: supportState(browser.store.capabilities.cartUndo))
            }
            Section("Current Session Status") {
                LabeledContent("Search", value: sessionState(included: browser.store.capabilities.search, unavailable: browser.searchUnavailable))
                LabeledContent("Cart detection", value: sessionState(included: browser.store.capabilities.cartDetection, unavailable: browser.cartDetectionUnavailable))
            }
            Section("Store Session") {
                Button("Reset \(browser.store.displayName) Session", role: .destructive) { confirmingReset = true }
                    .disabled(browser.resetPhase != .ready)
                Text("Clears this store's local browser data. It does not repair an invalid store configuration.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Diagnostics") {
                Button("Clear \(browser.store.displayName) Diagnostics") {
                    do { try browser.diagnostics.clear(storeID: browser.store.id); diagnosticsNotice = "Diagnostics cleared" }
                    catch { diagnosticsNotice = "Could not clear diagnostics" }
                    UIAccessibility.post(notification: .announcement, argument: diagnosticsNotice)
                }
            }
            if browser.resetPhase == .resetting {
                Section {
                    ProgressView("Resetting…")
                    Text("Clearing \(browser.store.displayName) website data. Store access is unavailable until this finishes.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let diagnosticsNotice {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(diagnosticsNotice).font(.subheadline.weight(.semibold))
                            Text("Your lists and store sessions are unchanged.").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { self.diagnosticsNotice = nil } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless).accessibilityLabel("Dismiss diagnostics notice")
                    }
                }
            }
            Section("About") {
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                Text("Your lists and shopping data stay on this device. ListRunner has no analytics or backend. Each retailer controls its own website and account data.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(browser.store.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(browser.resetPhase != .ready)
        .sheet(isPresented: $choosingRegion) {
            NavigationStack { StoreRegionScreen(brand: brand, visibility: visibility, onOpenStoreList: onOpenStoreList) }
        }
        .alert(browser.resetPhase == .failed ? "Could not reset \(browser.store.displayName) session" : "Reset \(browser.store.displayName) Session?",
               isPresented: Binding(get: { confirmingReset || browser.resetPhase == .failed },
                                    set: { if !$0 { confirmingReset = false } })) {
            if browser.resetPhase == .failed {
                Button("Retry") { browser.resetStoreSession() }
                Button("Cancel", role: .cancel) { browser.cancelFailedSessionReset() }
            } else {
                Button("Reset \(browser.store.displayName) Session", role: .destructive) {
                    confirmingReset = false
                    browser.resetStoreSession()
                }
                Button("Cancel", role: .cancel) { confirmingReset = false }
            }
        } message: {
            if browser.resetPhase == .failed {
                Text("Could not confirm \(browser.store.displayName) data was cleared. Your lists are unchanged.")
            } else {
                Text("This signs you out of \(browser.store.displayName) on this device and clears its local website data. Your ListRunner lists and other store sessions stay unchanged. A server-side cart may return when you sign in again.")
            }
        }
    }
}

private struct StoreSettingsScreen: View {
    let brand: StoreBrand
    @ObservedObject var sessions: StoreSessions
    @ObservedObject var visibility: StoreVisibilityPreferences
    let onOpenStoreList: ((StoreID) -> Void)?

    var body: some View {
        let store = visibility.selectedRegion(for: brand).id
        SettingsScreen(browser: sessions.browser(for: store), brand: brand, visibility: visibility,
                       onOpenStoreList: onOpenStoreList)
            .id(store)
    }
}

private struct WelcomeStoreSetupScreen: View {
    let store: StoreDefinition
    let enableStore: () -> Bool
    @State private var replacementBlocked = false

    var body: some View {
        Form {
            Section {
                Button {
                    replacementBlocked = !enableStore()
                } label: {
                    Text("Enable \(store.displayName)")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("welcome-enable-store")
                .accessibilityHint("Returns to this store’s grocery list without opening its website")
                .listRowBackground(Color.clear)
            }
            Section {
                LabeledContent("Search", value: supportState(store.capabilities.search))
                LabeledContent("Cart detection", value: supportState(store.capabilities.cartDetection))
                LabeledContent("Cart Undo", value: supportState(store.capabilities.cartUndo))
            } header: {
                Text("Included Support")
            } footer: {
                Text(store.homepage.host ?? "")
            }
        }
        .alert("Saved list needs attention", isPresented: $replacementBlocked) {
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This would replace a regional list that still has saved or unsaved items. Return to your saved items and move or clear them first. Nothing was changed.")
        }
        .navigationTitle(store.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func supportState(_ included: Bool) -> String {
        guard store.isConfigurationValid else { return "Unavailable — configuration invalid" }
        return included ? "Included" : "Not included"
    }
}

struct SettingsOverviewScreen: View {
    @ObservedObject var sessions: StoreSessions
    @ObservedObject var visibility: StoreVisibilityPreferences
    @State private var notice: String?
    @AppStorage(GroceryImportSource.preferenceKey) private var importSourceID = ""
    @AppStorage("appearance.v1") private var appearance = "system"
    @AppStorage(SiriDefaultList.preferenceKey) private var siriDefaultList = SiriDefaultList.inbox.rawValue
    @AppStorage(SyncFeature.preferenceKey) private var icloudSyncEnabled = true
    let importInProgress: Bool
    let importDestinationName: String
    let onOpenStoreList: (StoreID) -> Void
    var onOpenInbox: () -> Void = {}
    let onImportSourceSelected: () -> Void
    @State private var inboxDisableBlocked = false

    private var appearanceLabel: LocalizedStringKey {
        switch appearance {
        case "light": "Light"
        case "dark": "Dark"
        default: "System"
        }
    }

    private var siriFooter: LocalizedStringKey {
        switch SiriDefaultList(rawValue: siriDefaultList) ?? .inbox {
        case .inbox: "When you don’t name a list, Siri adds to Inbox and turns it on if needed. Try “Add items in ListRunner”."
        case .lastUsed: "When you don’t name a list, Siri adds to the list you last opened. Try “Add items in ListRunner”."
        case .ask: "When you don’t name a list, Siri asks which one to use. Try “Add items in ListRunner”."
        }
    }

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.menu)
                .accessibilityValue(Text(appearanceLabel))
                .accessibilityIdentifier("appearance-setting")
            } footer: {
                Text("System follows your device’s appearance setting.")
            }
            Section {
                NavigationLink("Manage Stores") {
                    StoreVisibilityScreen(sessions: sessions, visibility: visibility,
                                          onOpenStoreList: onOpenStoreList)
                }
                NavigationLink {
                    ShoppingCountryScreen(visibility: visibility)
                } label: {
                    LabeledContent("Country", value: visibility.shoppingCountryCode.map { ShoppingCountry.name($0) } ?? "Choose Country")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Country")
                .accessibilityValue(visibility.shoppingCountryCode.map { ShoppingCountry.name($0) } ?? "Choose Country")
                .accessibilityIdentifier("shopping-country")
                Toggle("Use local ingredient names", isOn: Binding(
                    get: { visibility.useLocalIngredientNames },
                    set: { visibility.setUseLocalIngredientNames($0) }
                ))
                .accessibilityIdentifier("use-local-ingredient-names")
            } footer: {
                Text("Uses the Country setting to adapt ingredient names in retailer searches. Your list and quantities stay unchanged.")
            }
            Section {
                Toggle("Inbox", isOn: Binding(
                    get: { visibility.inboxEnabled },
                    set: { if !visibility.setInboxEnabled($0) { inboxDisableBlocked = true } }
                ))
                .accessibilityIdentifier("inbox-setting")
                .alert("Inbox can’t be turned off yet", isPresented: $inboxDisableBlocked) {
                    Button("View Inbox", action: onOpenInbox)
                    Button("Cancel", role: .cancel) { }
                } message: {
                    if visibility.listLookupFailed {
                        Text("Your saved lists could not be checked. Save or retry your list changes before turning off Inbox. Nothing was changed.")
                    } else {
                        Text("Move or clear the items in your Inbox first. This includes Added and Skipped items. Nothing was changed.")
                    }
                }
            } header: {
                Text("Lists")
            } footer: {
                Text("A list for items that aren’t tied to a store yet.")
            }
            Section {
                Picker("Add to", selection: $siriDefaultList) {
                    Text("Inbox").tag(SiriDefaultList.inbox.rawValue)
                    Text("Last List Opened").tag(SiriDefaultList.lastUsed.rawValue)
                    Text("Ask Every Time").tag(SiriDefaultList.ask.rawValue)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("siri-default-list")
            } header: {
                Text("Siri")
            } footer: {
                Text(siriFooter)
            }
            if SyncFeature.available {
                Section {
                    Toggle("iCloud Sync", isOn: $icloudSyncEnabled)
                        .accessibilityIdentifier("icloud-sync-setting")
                        .onChange(of: icloudSyncEnabled) { _ in
                            LocalDataController.forApp().refreshSync()
                        }
                } header: {
                    Text("iCloud")
                } footer: {
                    Text("Your lists sync through your iCloud account across your devices. Turning this off keeps everything on this device and stops syncing; it does not delete your iCloud data.")
                }
            }
            Section {
                Toggle("Auto-scroll to results", isOn: Binding(
                    get: { visibility.autoScrollToResults },
                    set: { visibility.setAutoScrollToResults($0) }
                ))
                .accessibilityIdentifier("auto-scroll-to-results")
            } header: {
                Text("Shopping")
            } footer: {
                Text("Move to the product results when searching for a list item. Available for supported stores.")
            }
            Section {
                Picker("Default import source", selection: $importSourceID) {
                    Text("Choose each time").tag("")
                    Text("Apple Reminders").tag(GroceryImportSource.paprika.rawValue)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("import-default-source-setting")
                .disabled(importInProgress)
                NavigationLink {
                    ImportSourceSelectionScreen(selectedSourceID: importSourceID, destinationName: importDestinationName) { _ in
                        onImportSourceSelected()
                    }
                } label: {
                    LabeledContent("Import source", value: GroceryImportSource(rawValue: importSourceID) == .paprika ? "Apple Reminders" : "Choose source")
                }
                .accessibilityIdentifier("import-source-setting")
                .disabled(importInProgress)
            } header: {
                Text("Importing")
            } footer: {
                Text("When Apple Reminders is the default, pressing Import starts that import straight away. You can also set this from Import items. Sharing text from Paprika, Notes, OurGroceries or other apps can’t be the default, because it doesn’t import by itself.")
            }
            Section("Diagnostics") {
                Button("Clear All Diagnostics") {
                    do { try sessions.diagnostics.clear(); notice = "Diagnostics cleared" }
                    catch { notice = "Could not clear diagnostics" }
                    UIAccessibility.post(notification: .announcement, argument: notice)
                }
                if let notice {
                    HStack {
                        Text(notice).font(.subheadline.weight(.semibold))
                        Spacer()
                        Button { self.notice = nil } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                            .buttonStyle(.borderless).accessibilityLabel("Dismiss diagnostics notice")
                    }
                }
            }
            Section("Privacy") {
                Text(SyncFeature.available && icloudSyncEnabled
                    ? "Your lists stay on this device unless iCloud Sync is on, in which case they sync through your iCloud account. Each store has its own list, browser session, reset and automation capabilities. Store account status is managed by the retailer; ListRunner does not read your credentials."
                    : "Your lists stay on this device. Each store has its own list, browser session, reset and automation capabilities. Store account status is managed by the retailer; ListRunner does not read your credentials.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ImportSourceSelectionScreen: View {
    let selectedSourceID: String
    let destinationName: String
    let onUseSource: (GroceryImportSource) -> Void
    @AppStorage(GroceryImportSource.preferenceKey) private var storedImportSourceID = ""

    var body: some View {
        List {
            Section {
                Text("Choose where to import your groceries from. Your last successful source is remembered for next time. You can choose a different source in Settings.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Sources") {
                NavigationLink {
                    PaprikaImportInstructionsScreen(destinationName: destinationName) {
                        onUseSource(.paprika)
                    }
                } label: {
                    HStack {
                        Label {
                            VStack(alignment: .leading) {
                                Text("Apple Reminders")
                                Text("Import a Reminders list").font(.subheadline).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "checklist")
                        }
                        Spacer()
                        if GroceryImportSource(rawValue: selectedSourceID) == .paprika {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityIdentifier("import-source-paprika")
                .accessibilityValue(GroceryImportSource(rawValue: selectedSourceID) == .paprika ? "Last used" : "Not used yet")
                NavigationLink {
                    ShareImportInstructionsScreen()
                } label: {
                    HStack {
                        Label {
                            VStack(alignment: .leading) {
                                Text("From Paprika, Notes or other apps")
                                Text("Share text to ListRunner").font(.subheadline).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        Spacer()
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityIdentifier("import-source-share")
            }
            Section {
                Toggle("Use Apple Reminders as my default import source", isOn: Binding(
                    get: { GroceryImportSource(rawValue: storedImportSourceID) == .paprika },
                    set: { storedImportSourceID = $0 ? GroceryImportSource.paprika.rawValue : "" }
                ))
                .accessibilityIdentifier("import-default-source-toggle")
            } footer: {
                Text("When this is on, pressing Import starts the Apple Reminders import straight away. You can change this later in Settings. Sharing text from Paprika, Notes, OurGroceries or other apps can’t be the default, because it doesn’t import by itself.")
            }
        }
        .navigationTitle("Import items")
        .navigationBarTitleDisplayMode(.large)
    }
}

struct ShareImportInstructionsScreen: View {
    var body: some View {
        List {
            Section {
                Text("In Paprika, Notes or OurGroceries, tap Share, then choose ListRunner.")
                Text("You will see the items in a review list — untick anything you do not want, choose a list, then tap Add. This stays separate from your Reminders import choice above.")
                Text("In OurGroceries, category headings and crossed-off items start unticked, so only the items you still need are added unless you tick them.")
            }
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .navigationTitle("From Paprika, Notes or other apps")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PaprikaImportInstructionsScreen: View {
    @AppStorage(GroceryImportSource.preferenceKey) private var importSourceID = ""
    @AppStorage(GroceryImportSource.remindersListIDKey) private var remindersListID = ""
    @AppStorage(GroceryImportSource.remindersListNameKey) private var remindersListName = ""
    @AppStorage(GroceryImportSource.removeRemindersKey) private var removeRemindersAfterImport = true
    let destinationName: String
    let onUse: () -> Void

    var body: some View {
        List {
            Section {
                Text("Choose your Reminders list below, then import.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                NavigationLink {
                    PaprikaRemindersListScreen { list in
                        remindersListID = list.id
                        remindersListName = list.name
                    }
                } label: {
                    LabeledContent("Reminders list", value: remindersListID.isEmpty ? "Choose list" : remindersListName)
                }
                .accessibilityIdentifier("paprika-reminders-list-setting")
                Toggle("Remove reminders after import", isOn: $removeRemindersAfterImport)
                    .accessibilityIdentifier("remove-reminders-after-import")
            } footer: {
                if removeRemindersAfterImport {
                    if remindersListID.isEmpty {
                        Text("Imported reminders are removed after saving.")
                    } else {
                        Text("Imported reminders are removed from ‘\(remindersListName)’ after saving.")
                    }
                } else {
                    Text("Reminders are kept and updated as you shop.")
                }
            }
            Section {
                Toggle("Use Apple Reminders as my default import source", isOn: Binding(
                    get: { GroceryImportSource(rawValue: importSourceID) == .paprika },
                    set: { importSourceID = $0 ? GroceryImportSource.paprika.rawValue : "" }
                ))
                .accessibilityIdentifier("import-default-source-toggle")
            } footer: {
                Text("When this is on, pressing Import starts this import straight away next time. You can change this later in Settings.")
            }
            Section {
                Button(action: onUse) {
                    Text("Import to \(destinationName)")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .accessibilityIdentifier("import-paprika-groceries")
                .accessibilityHint("Imports unchecked groceries from Apple Reminders into your selected store list. Requests Reminders access if needed.")
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            Section {
                DisclosureGroup("More about importing") {
                    Text("Only unchecked reminders are imported. ListRunner asks for Reminders access when you choose a list or import.")
                    if removeRemindersAfterImport {
                        Text("Reminders are removed only after groceries are saved. If removal fails, import again to retry without duplicating those saved reminders.")
                    } else {
                        Text("Marking an item Added checks its linked reminder. Pending or Skipped unchecks it. Editing an item updates its linked reminder. These updates are best effort, not ongoing sync.")
                    }
                    Text("From Paprika, tap Share, then choose ListRunner to add the shared text directly. Sharing the same items again merges matching items. A Reminders import doesn’t refresh existing ListRunner items.")
                }
            }
        }
        .navigationTitle("Import from Reminders")
        .navigationBarTitleDisplayMode(.large)
    }
}

struct PaprikaRemindersListScreen: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var reminders = PaprikaReminders()
    @AppStorage(GroceryImportSource.removeRemindersKey) private var removeAfterImport = true
    @State private var lists: [PaprikaReminders.SourceList] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var permissionDenied = false
    let onSelect: (PaprikaReminders.SourceList) -> Void

    var body: some View {
        List {
            Section {
                Text("Choose your Reminders list.")
                if removeAfterImport {
                    Text("Imported reminders will be removed only from the list you choose, after your groceries are saved.")
                }
            }
            if loading { ProgressView("Loading Reminders lists…") }
            if let errorMessage {
                Text(errorMessage)
                if permissionDenied {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
                Button("Try again") { Task { await loadLists() } }
            } else if !loading && lists.isEmpty {
                Text("No Reminders lists are available. Create or choose a Reminders list, then try again.")
                Button("Refresh lists") { Task { await loadLists() } }
            }
            Section("Reminders lists") {
                ForEach(lists) { list in
                    Button {
                        onSelect(list)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(list.name)
                            Text(list.account).font(.caption).foregroundStyle(.secondary)
                            if removeAfterImport && !list.allowsRemoval {
                                Text("Read-only. Go back and turn off removal to import from this list.").font(.caption)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .disabled(removeAfterImport && !list.allowsRemoval)
                    .accessibilityIdentifier("paprika-reminders-list-" + list.id)
                }
            }
        }
        .navigationTitle("Choose Reminders list")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadLists() }
    }

    @MainActor private func loadLists() async {
        loading = true
        errorMessage = nil
        permissionDenied = false
        defer { loading = false }
        do { lists = try await reminders.availableLists() }
        catch let error as PaprikaImportError {
            permissionDenied = error == .permissionDenied
            errorMessage = String(localized: error.message)
        }
        catch { errorMessage = String(localized: PaprikaImportError.access.message) }
    }
}

struct StoreVisibilityScreen: View {
    @Environment(\.colorScheme) private var colorScheme
    @Query private var allItems: [GroceryItem]
    @ObservedObject var sessions: StoreSessions
    @ObservedObject var visibility: StoreVisibilityPreferences
    // Non-nil only for the welcome entry point. Normal management retains all
    // settings, toggles and region/session controls.
    var onWelcomeStoreEnabled: ((StoreID) -> Void)? = nil
    var onOpenStoreList: ((StoreID) -> Void)? = nil
    @State private var searchText = ""
    @State private var selectedBrand: StoreBrand?

    private var catalogueDefinitions: [StoreDefinition] {
        #if DEBUG
        // Presentation-only fixture: no registry, browser or production metadata
        // changes. It exercises mixed sections without shipping another retailer.
        let environment = ProcessInfo.processInfo.environment
        if environment["LISTRUNNER_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
           environment["LISTRUNNER_COUNTRY_TEST_CATALOGUE"] == "mixed" {
            return sessions.definitions.map { definition in
                guard definition.id == .bunnings else { return definition }
                return StoreDefinition(schemaVersion: definition.schemaVersion, id: definition.id,
                    displayName: definition.displayName, serviceArea: .init(countryCodes: ["NZ"]),
                    homepage: definition.homepage, allowedHosts: definition.allowedHosts, search: definition.search,
                    addedColor: definition.addedColor, brandColors: definition.brandColors,
                    automationSchemaVersion: definition.automationSchemaVersion,
                    categories: definition.categories,
                    category: definition.category,
                    capabilities: definition.capabilities, cart: definition.cart)
            }
        }
        #endif
        return sessions.definitions
    }

    private var nonEmptyListIDs: Set<UUID> {
        Set(allItems.flatMap { item in
            item.listIDs.filter { id in StoreID.allCases.contains(where: { $0.listID == id }) }
        })
    }

    var body: some View {
        let sections = StoreBrand.sections(catalogueDefinitions, countryCode: visibility.shoppingCountryCode,
                                               search: searchText, enabledIDs: visibility.shoppingVisibleIDs(in: catalogueDefinitions))
        ZStack {
            // Keep the native scroll controller attached during empty searches.
            // Replacing it with a non-scrolling view disconnects the large-title
            // navigation bar while search/appearance transitions are in flight.
            StoreManagementTable(sections: sections, searching: !searchText.isEmpty,
                                 selectBrand: { selectedBrand = $0 })
                .accessibilityHidden(sections.isEmpty && !searchText.isEmpty)
            if sections.isEmpty && !searchText.isEmpty {
                VStack {
                    ContentUnavailableView("No stores found", systemImage: "magnifyingglass",
                                           description: Text("Try a different store name."))
                    Button("Clear Search") { searchText = "" }
                        .frame(minHeight: 44)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Colour the hosting view's safe areas as well as the UIKit table.
        // Extending only this background preserves native scroll/search insets.
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search stores")
        .navigationTitle("Manage Stores")
        // The inline native title avoids the large-title/search fade state
        // getting stuck across a live system appearance change.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(Color(uiColor: .systemGroupedBackground), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        // Refresh the native title/search chrome when appearance changes even
        // while search owns the bar. Do not set a global UIKit appearance.
        .toolbarColorScheme(colorScheme, for: .navigationBar)
        .onAppear { visibility.updateNonEmptyListIDs(nonEmptyListIDs) }
        .onChange(of: nonEmptyListIDs) { _, ids in visibility.updateNonEmptyListIDs(ids) }
        .navigationDestination(isPresented: Binding(get: { selectedBrand != nil }, set: { if !$0 { selectedBrand = nil } })) {
            if let selectedBrand {
                if let onWelcomeStoreEnabled {
                    let store = visibility.selectedRegion(for: selectedBrand)
                    WelcomeStoreSetupScreen(store: store) {
                        guard visibility.setBrandVisible(true, brand: selectedBrand) else { return false }
                        onWelcomeStoreEnabled(store.id)
                        return true
                    }
                } else {
                    StoreSettingsScreen(brand: selectedBrand, sessions: sessions, visibility: visibility,
                                        onOpenStoreList: onOpenStoreList)
                }
            }
        }
    }
}

private struct StoreRegionScreen: View {
    let brand: StoreBrand
    @ObservedObject var visibility: StoreVisibilityPreferences
    let onOpenStoreList: ((StoreID) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var pendingRegion: StoreID?
    @State private var regionChangeBlocked = false
    private var availableRegions: [StoreDefinition] { brand.regions.filter(\.isAvailableForShopping) }

    var body: some View {
        List {
            Section {
                Text("Regional lists and logins are kept separate. Country never switches an enabled store. If your active region is disabled, returning to your list selects an enabled store.")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Text("Regional website").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(availableRegions, id: \.id) { region in
                    Button {
                        if region.id == visibility.selectedRegion(for: brand).id { dismiss() }
                        else { pendingRegion = region.id }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(region.id.regionalCountryCode.map { ShoppingCountry.name($0) } ?? region.displayName)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if region.id == visibility.selectedRegion(for: brand).id {
                                    Image(systemName: "checkmark").accessibilityHidden(true)
                                }
                            }
                            Text(region.homepage.host ?? "").font(.footnote).foregroundStyle(.primary)
                            if !region.capabilities.search { Text("Browsing only — no store automation").font(.footnote).foregroundStyle(.primary) }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("store-region-\(region.id.rawValue)")
                    .accessibilityAddTraits(region.id == visibility.selectedRegion(for: brand).id ? .isSelected : [])
                    .accessibilityHint("Selecting a different regional website asks for confirmation and keeps existing lists and sessions.")
                }
            }
        }
        .navigationTitle("\(brand.name) region")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button("Done") { dismiss() }
                .font(.body).frame(maxWidth: .infinity, minHeight: 44)
                .buttonStyle(.borderedProminent).padding()
                .background(Color(uiColor: .systemGroupedBackground))
                .alert("Region can’t be changed yet", isPresented: $regionChangeBlocked) {
                    Button("View List") {
                        if let affected = StoreID.allCases.first(where: {
                            $0.brandID == brand.id && visibility.visibleIDs.contains($0) && visibility.nonEmptyListIDs.contains($0.listID)
                        }) {
                            dismiss()
                            onOpenStoreList?(affected)
                        } else {
                            dismiss()
                        }
                    }
                    Button("Cancel", role: .cancel) { pendingRegion = nil }
                } message: {
                    if visibility.listLookupFailed {
                        Text("Your saved lists could not be checked. Save or retry your list changes before switching regions. Nothing was changed.")
                    } else {
                        Text("The enabled region has saved items, including Added or Skipped items. Move them to another store or clear its list before switching regions. Nothing was changed.")
                    }
                }
        }
        .alert("Change \(brand.name) region?", isPresented: Binding(get: { pendingRegion != nil }, set: { if !$0 { pendingRegion = nil } })) {
            Button("Use this regional website") {
                if let id = pendingRegion, !visibility.chooseRegion(id, for: brand) {
                    regionChangeBlocked = true
                } else {
                    pendingRegion = nil
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) { pendingRegion = nil }
        } message: {
            Text("Your old region's list and website session are kept. If this brand is enabled, the new region replaces it in the chooser. If your active region is disabled, returning to your list selects an enabled store. No store website is opened automatically.")
        }
    }
}

private struct ShoppingCountryScreen: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var visibility: StoreVisibilityPreferences
    @State private var searchText = ""

    private var codes: [String] {
        ShoppingCountry.codes.filter {
            searchText.isEmpty || ShoppingCountry.name($0).localizedCaseInsensitiveContains(searchText)
                || $0.localizedCaseInsensitiveContains(searchText)
        }.sorted { ShoppingCountry.name($0).localizedStandardCompare(ShoppingCountry.name($1)) == .orderedAscending }
    }

    var body: some View {
        List {
            Section {
                Text("Choose where you shop, not necessarily where you are. The initial suggestion comes from your device region, not your location. This choice stays on your device and does not restrict which stores you can enable.")
                    .font(.footnote).foregroundStyle(.primary)
            }
            Section {
                ForEach(codes, id: \.self) { code in
                    Button {
                        visibility.setShoppingCountry(code)
                        dismiss()
                    } label: {
                        HStack {
                            Text(ShoppingCountry.name(code)).foregroundStyle(.primary)
                            Spacer()
                            if code == visibility.shoppingCountryCode {
                                Image(systemName: "checkmark").accessibilityHidden(true)
                            }
                        }
                    }
                    .accessibilityIdentifier("shopping-country-\(code)")
                    .accessibilityAddTraits(code == visibility.shoppingCountryCode ? .isSelected : [])
                }
            }
            if codes.isEmpty { Text("No countries found. Try another name or country code.") }
        }
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search countries")
        .navigationTitle("Country")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// UITableView supplies the actual native section index, including accessibility,
// tap/drag navigation on every supported iOS (17+).
// SwiftUI's sectionIndexLabel is only available from iOS 26.
private struct StoreManagementTable: UIViewControllerRepresentable {
    let sections: [StoreBrand.Section]
    let searching: Bool
    let selectBrand: (StoreBrand) -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller(model: self)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.model = self
        controller.tableView.reloadData()
    }

    final class Controller: UITableViewController {
        var model: StoreManagementTable

        init(model: StoreManagementTable) {
            self.model = model
            super.init(style: .insetGrouped)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidLoad() {
            super.viewDidLoad()
            tableView.accessibilityIdentifier = "manage-stores-table"
            tableView.backgroundColor = .systemGroupedBackground
            tableView.rowHeight = UITableView.automaticDimension
            tableView.estimatedRowHeight = 54
            tableView.estimatedSectionHeaderHeight = 40
            tableView.sectionIndexColor = .systemBlue
            tableView.sectionIndexBackgroundColor = .clear
            tableView.sectionIndexMinimumDisplayRowCount = 0
            tableView.keyboardDismissMode = .interactive
        }

        override func numberOfSections(in tableView: UITableView) -> Int { model.sections.count }

        override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            model.sections[section].brands.count
        }

        override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let brand = model.sections[indexPath.section].brands[indexPath.row]
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.textLabel?.text = brand.name
            cell.textLabel?.font = .preferredFont(forTextStyle: .body)
            cell.textLabel?.adjustsFontForContentSizeCategory = true
            cell.textLabel?.numberOfLines = 0
            cell.accessoryType = .disclosureIndicator
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = brand.name
            cell.accessibilityTraits = .button
            cell.accessibilityIdentifier = "manage-store-\(brand.id)"
            return cell
        }

        override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            tableView.deselectRow(at: indexPath, animated: false)
            model.selectBrand(model.sections[indexPath.section].brands[indexPath.row])
        }

        override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
            let group = model.sections[section]
            let header = UITableViewHeaderFooterView(reuseIdentifier: nil)
            header.contentConfiguration = UIHostingConfiguration {
                VStack(alignment: .leading, spacing: 12) {
                    if group.beginsOtherStores {
                        if model.sections.contains(where: { $0.indexTitle == nil && $0.title.hasPrefix("Stores in ") }) {
                            Divider().padding(.top, 8)
                        } else {
                            Text("No supported stores for this country yet.")
                                .font(.footnote).foregroundStyle(Color(uiColor: .label))
                        }
                        Text("OTHER STORES").font(.footnote).foregroundStyle(Color(uiColor: .label))
                    }
                    Text(group.title.uppercased()).font(.footnote).foregroundStyle(Color(uiColor: .label))
                        .accessibilityAddTraits(.isHeader)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .margins(.horizontal, 16)
            .margins(.vertical, 10)
            header.backgroundConfiguration = .clear()
            return header
        }

        override func sectionIndexTitles(for tableView: UITableView) -> [String]? {
            let titles = model.sections.compactMap(\.indexTitle)
            return model.searching || titles.isEmpty ? nil : titles
        }

        override func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
            model.sections.firstIndex { $0.indexTitle == title } ?? 0
        }
    }
}

struct PersistenceWarning: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Changes may not be saved", systemImage: "exclamationmark.triangle")
                .font(.subheadline.weight(.semibold))
            Text("Shopping can continue. ListRunner will retry on your next change or when you return to the app.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}
