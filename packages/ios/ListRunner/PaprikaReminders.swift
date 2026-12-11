import Combine
import EventKit
import Foundation

struct PaprikaReminderSnapshot: Equatable {
    let id: String
    let title: String
    let creationDate: Date?
}

struct StagedPaprikaItem {
    let reminderID: String?
    let grocery: ParsedGrocery
}

enum PaprikaImportError: Error, Equatable {
    case access
    case permissionDenied
    case listNotFound
    case noNewItems
    case noUncheckedItems
    case noReadableItems
    case transaction

    var message: LocalizedStringResource {
        switch self {
        case .access:
            "Could not access Apple Reminders. Try again. Your list is unchanged. You can still type or paste groceries."
        case .permissionDenied:
            "Allow full Reminders access in Settings so ListRunner can read and manage your imported reminders. Your list is unchanged."
        case .listNotFound:
            "Your selected Reminders list is no longer available. Choose another Reminders list. Your list is unchanged."
        case .noNewItems:
            "These items are already in your list. Export new groceries to your Reminders list, then import again. Existing items aren’t refreshed."
        case .noUncheckedItems:
            "No unchecked groceries found in your selected Reminders list. Export your groceries to this list first. Checked items aren’t imported."
        case .noReadableItems:
            "No readable new groceries found. Check that your exported Apple reminders have grocery names, then try again. Your list is unchanged."
        case .transaction:
            "Could not save the imported groceries. Your list is unchanged. Try importing again."
        }
    }
}

enum PaprikaImportPlanner {
    private static let titleSeparators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;•·-–—"))

    private static func parseTitle(_ title: String, parser: IngredientParser) -> ParsedGrocery? {
        guard !title.trimmingCharacters(in: titleSeparators).isEmpty else { return nil }
        // The reminder already defines the item boundary; commas are not list syntax here.
        return parser.parseRecord(title)?.grocery
    }

    static func canRemove(calendarID: String, selectedCalendarID: String, title: String?, originalTitle: String, isCompleted: Bool) -> Bool {
        !selectedCalendarID.isEmpty && calendarID == selectedCalendarID && title == originalTitle && !isCompleted
    }
    static func removalCandidates(reminders: [PaprikaReminderSnapshot], savedIDs: Set<String>, parser: IngredientParser = .application) -> [PaprikaReminderSnapshot] {
        var seen = Set<String>()
        return reminders.filter {
            savedIDs.contains($0.id) && !$0.id.isEmpty && seen.insert($0.id).inserted
                && parseTitle($0.title, parser: parser) != nil
        }
    }

    /// Used only when staging produced no rows. Do not call a blank title
    /// "already imported" just because it was ignored by the parser.
    static func emptyImportError(reminders: [PaprikaReminderSnapshot], existingIDs: Set<String>, parser: IngredientParser = .application) -> PaprikaImportError {
        if reminders.isEmpty { return .noUncheckedItems }
        let readable = reminders.filter { !$0.id.isEmpty && parseTitle($0.title, parser: parser) != nil }
        if !readable.isEmpty && readable.allSatisfy({ existingIDs.contains($0.id) }) { return .noNewItems }
        return .noReadableItems
    }

    static func stage(reminders: [PaprikaReminderSnapshot], existingIDs: Set<String>, parser: IngredientParser = .application) -> [StagedPaprikaItem] {
        let ordered = reminders.sorted { lhs, rhs in
            switch (lhs.creationDate, rhs.creationDate) {
            case let (left?, right?) where left != right: return left < right
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.id < rhs.id
            }
        }

        var seen = existingIDs
        var staged: [StagedPaprikaItem] = []
        for reminder in ordered {
            guard !reminder.id.isEmpty, seen.insert(reminder.id).inserted else { continue }
            guard let grocery = parseTitle(reminder.title, parser: parser) else { continue }
            staged.append(StagedPaprikaItem(reminderID: reminder.id, grocery: grocery))
        }
        return staged
    }
}

struct ReminderWriteback: Equatable {
    let reminderID: String
    let title: String
    let isCompleted: Bool
}

/// Serializes writes per Reminder and coalesces mutations that have not started.
/// The executor is deliberately injectable so queue ordering can be tested without
/// touching a user's Reminders database.
@MainActor
final class ReminderWritebackQueue {
    typealias Executor = @MainActor (ReminderWriteback) async -> Void
    private let execute: Executor
    private var queued: [String: ReminderWriteback] = [:]
    private var running: Set<String> = []

    init(execute: @escaping Executor) { self.execute = execute }

    func enqueue(_ write: ReminderWriteback) {
        queued[write.reminderID] = write
        guard running.insert(write.reminderID).inserted else { return }
        Task { @MainActor [weak self] in await self?.drain(write.reminderID) }
    }

    func cancelQueued(reminderID: String) { queued.removeValue(forKey: reminderID) }

    private func drain(_ reminderID: String) async {
        while let next = queued.removeValue(forKey: reminderID) {
            await execute(next)
        }
        running.remove(reminderID)
        // Close the enqueue-at-drain-boundary race without ever running two
        // writes for this reminder concurrently.
        if queued[reminderID] != nil, running.insert(reminderID).inserted {
            await drain(reminderID)
        }
    }
}

@MainActor
final class PaprikaReminders: ObservableObject {
    // The app's one instance, shared with Siri so a voice add sees an import in
    // progress and queues Reminders write-back on the same queue.
    static let shared = PaprikaReminders()
    @Published private(set) var importing = false
    private(set) var snapshotListName: String?
    private let eventStore: EKEventStore
    private let writeQueue: ReminderWritebackQueue

    init(eventStore: EKEventStore = EKEventStore()) {
        self.eventStore = eventStore
        self.writeQueue = ReminderWritebackQueue { [weak eventStore] write in
            guard let eventStore,
                  let reminder = eventStore.calendarItem(withIdentifier: write.reminderID) as? EKReminder else { return }
            reminder.title = write.title
            reminder.isCompleted = write.isCompleted
            reminder.completionDate = write.isCompleted ? Date() : nil
            do { try eventStore.save(reminder, commit: true) }
            catch {
                // Best effort by design. A later local mutation may issue a new write.
            }
        }
    }

    struct SourceList: Identifiable {
        let id: String
        let name: String
        let account: String
        let allowsRemoval: Bool
    }

    func availableLists() async throws -> [SourceList] {
        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] {
            if fixture == "accessDenied" { throw PaprikaImportError.permissionDenied }
            if fixture == "accessError" { throw PaprikaImportError.access }
            if fixture == "missing" { return [] }
            return [SourceList(id: "fixture-paprika", name: "Paprika", account: "Test account", allowsRemoval: true),
                    SourceList(id: "fixture-weekly", name: fixture == "multiple" ? "Paprika" : "Weekly Shopping", account: "Other test account", allowsRemoval: true)]
        }
        #endif
        try await requestAccessIfNeeded()
        return eventStore.calendars(for: .reminder).map {
            SourceList(id: $0.calendarIdentifier, name: $0.title, account: $0.source.title,
                       allowsRemoval: $0.allowsContentModifications)
        }.sorted {
            if ($0.name == "Paprika") != ($1.name == "Paprika") { return $0.name == "Paprika" }
            return ($0.name, $0.account, $0.id) < ($1.name, $1.account, $1.id)
        }
    }

    func fetchPaprikaSnapshot(calendarID: String) async throws -> [PaprikaReminderSnapshot] {
        guard !importing else { throw PaprikaImportError.access }
        importing = true
        snapshotListName = nil

        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] {
            switch fixture {
            case "missing": throw PaprikaImportError.listNotFound
            case "accessDenied": throw PaprikaImportError.permissionDenied
            case "accessError": throw PaprikaImportError.access
            case "empty": return []
            case "blank": return [PaprikaReminderSnapshot(id: "blank", title: " • ", creationDate: nil)]
            default: break
            }
            snapshotListName = calendarID == "fixture-weekly" ? "Weekly Shopping" : "Paprika"
            if calendarID == "fixture-weekly" {
                return [PaprikaReminderSnapshot(id: "weekly-eggs", title: "eggs", creationDate: nil)]
            }
            var reminders = [
                PaprikaReminderSnapshot(id: "test-milk-reminder", title: "2L milk", creationDate: Date(timeIntervalSince1970: 1)),
                PaprikaReminderSnapshot(id: "test-bread-reminder", title: "bread", creationDate: Date(timeIntervalSince1970: 2)),
                PaprikaReminderSnapshot(id: "test-blank-reminder", title: " •  ", creationDate: Date(timeIntervalSince1970: 3))
            ]
            if fixture == "additional" {
                reminders.append(PaprikaReminderSnapshot(id: "test-apples-reminder", title: "apples", creationDate: Date(timeIntervalSince1970: 4)))
            }
            return reminders
        }
        #endif

        try await requestAccessIfNeeded()
        guard let calendar = eventStore.calendars(for: .reminder).first(where: { $0.calendarIdentifier == calendarID }) else {
            throw PaprikaImportError.listNotFound
        }

        let predicate = eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: [calendar])
        snapshotListName = calendar.title
        let fetched: [EKReminder]? = await withCheckedContinuation { continuation in
            eventStore.fetchReminders(matching: predicate) { continuation.resume(returning: $0) }
        }
        guard let reminders = fetched else { throw PaprikaImportError.access }
        return reminders.compactMap { reminder in
            guard !reminder.isCompleted,
                  !reminder.calendarItemIdentifier.isEmpty,
                  let title = reminder.title else { return nil }
            return PaprikaReminderSnapshot(id: reminder.calendarItemIdentifier, title: title, creationDate: reminder.creationDate)
        }
    }

    func desiredWriteback(for item: GroceryItem) -> ReminderWriteback? {
        guard let reminderID = item.paprikaReminderID else { return nil }
        var parts: [String] = []
        if let amount = item.quantityAmount { parts.append(String(amount)) }
        if let unit = item.quantityUnit?.trimmingCharacters(in: .whitespacesAndNewlines), !unit.isEmpty { parts.append(unit) }
        parts.append(item.name)
        return ReminderWriteback(reminderID: reminderID, title: parts.joined(separator: " "), isCompleted: item.status == .added)
    }

    /// Called only after the corresponding local groceries are durably saved.
    /// Revalidate source identity/content before each destructive operation.
    /// Return failures without rolling back already saved groceries.
    func removeImportedReminders(_ snapshot: [PaprikaReminderSnapshot], calendarID: String) -> Int {
        #if DEBUG
        if ProcessInfo.processInfo.environment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] != nil {
            return 0 // Fixtures must never remove real reminders.
        }
        #endif
        guard let calendar = eventStore.calendars(for: .reminder).first(where: { $0.calendarIdentifier == calendarID }),
              calendar.allowsContentModifications else { return snapshot.count }
        var failed = 0
        for source in snapshot {
            guard let reminder = eventStore.calendarItem(withIdentifier: source.id) as? EKReminder else { continue }
            guard PaprikaImportPlanner.canRemove(calendarID: reminder.calendar.calendarIdentifier,
                    selectedCalendarID: calendar.calendarIdentifier, title: reminder.title,
                    originalTitle: source.title, isCompleted: reminder.isCompleted) else {
                failed += 1
                continue
            }
            writeQueue.cancelQueued(reminderID: source.id)
            do { try eventStore.remove(reminder, commit: true) }
            catch { failed += 1 }
        }
        return failed
    }

    func queueWriteback(_ write: ReminderWriteback) {
        writeQueue.enqueue(write)
    }

    func cancelQueuedWriteback(for item: GroceryItem) {
        guard let reminderID = item.paprikaReminderID else { return }
        writeQueue.cancelQueued(reminderID: reminderID)
    }

    func finishImport() { importing = false }

    private func requestAccessIfNeeded() async throws {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess, .authorized:
            return
        case .notDetermined:
            let granted: Bool
            do {
                granted = try await eventStore.requestFullAccessToReminders()
            } catch {
                throw PaprikaImportError.access
            }
            guard granted else { throw PaprikaImportError.permissionDenied }
        case .writeOnly, .denied:
            throw PaprikaImportError.permissionDenied
        case .restricted:
            throw PaprikaImportError.access
        @unknown default:
            throw PaprikaImportError.access
        }
    }
}
