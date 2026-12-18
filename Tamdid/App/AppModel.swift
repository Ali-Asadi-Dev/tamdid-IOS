import Foundation
import Observation
import TamdidCore
import TamdidData

/// The single source of truth for the app: loads, mutates and saves `AppData`, and keeps
/// reminders in sync. Views read it from the environment and call its intent methods.
@Observable
@MainActor
final class AppModel {
    private(set) var data: AppData
    private(set) var isLoaded = false
    /// Set when saving fails, so the UI can tell the user instead of losing data silently.
    var lastError: String?

    let catalog: ServiceCatalog
    private var store: FileStore?
    private let openStore: (() throws -> FileStore)?
    private let reminders: ReminderScheduling
    private let clock: () -> CivilDate

    init(
        store: FileStore?,
        openStore: (() throws -> FileStore)? = nil,
        catalog: ServiceCatalog,
        reminders: ReminderScheduling,
        initialData: AppData = AppData(),
        clock: @escaping () -> CivilDate = { CivilDate.today() }
    ) {
        self.store = store
        self.openStore = openStore
        self.catalog = catalog
        self.reminders = reminders
        self.data = initialData
        self.clock = clock
        if store == nil && openStore == nil { isLoaded = true }
    }

    var today: CivilDate { clock() }
    var settings: AppSettings { data.settings }
    var subscriptions: [Subscription] { data.subscriptions }

    var insights: Insights {
        Insights(subscriptions: data.subscriptions, settings: data.settings, today: today)
    }

    func subscription(id: UUID) -> Subscription? {
        data.subscriptions.first { $0.id == id }
    }

    // MARK: - Loading and saving

    func load(defaultLanguage: AppLanguage) {
        guard !isLoaded else { return }
        do {
            if store == nil { store = try openStore?() }
            guard let store else { return }
            let defaults = AppData(settings: .defaults(for: defaultLanguage))
            do {
                data = try store.load() ?? defaults
            } catch StorageError.unreadableBackup {
                // Preserve malformed JSON before offering a fresh start.
                let backup = store.url.deletingLastPathComponent()
                    .appendingPathComponent("data-unreadable-\(UUID().uuidString).json")
                try FileManager.default.moveItem(at: store.url, to: backup)
                data = defaults
            }
            lastError = nil
        } catch {
            // A protected or newer file may become readable later. Never overwrite it.
            lastError = error.localizedDescription
            return
        }
        isLoaded = true
        Task { await reminders.reschedule(data) }
    }

    /// Publish a snapshot and refresh reminders only after persistence succeeds.
    @discardableResult
    func update(_ change: (inout AppData) -> Void) -> Bool {
        guard isLoaded else { return false }
        var next = data
        change(&next)
        lastError = nil
        guard next != data else { return true }
        do {
            try store?.save(next)
        } catch {
            lastError = error.localizedDescription
            return false
        }
        data = next
        Task { [next] in await reminders.reschedule(next) }
        return true
    }

    // MARK: - Intents

    @discardableResult
    func save(_ subscription: Subscription) -> Bool {
        update { data in
            if let index = data.subscriptions.firstIndex(where: { $0.id == subscription.id }) {
                data.subscriptions[index] = subscription
            } else {
                data.subscriptions.append(subscription)
            }
        }
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        update { $0.subscriptions.removeAll { $0.id == id } }
    }

    func modify(id: UUID, _ change: (inout Subscription) -> Void) {
        update { data in
            guard let index = data.subscriptions.firstIndex(where: { $0.id == id }) else { return }
            change(&data.subscriptions[index])
        }
    }

    func pause(id: UUID) { modify(id: id) { $0.pause(on: today) } }
    func resume(id: UUID) { modify(id: id) { $0.resume(on: today) } }
    func cancel(id: UUID) { modify(id: id) { $0.cancel(on: today) } }

    func updateSettings(_ change: (inout AppSettings) -> Void) {
        update { change(&$0.settings) }
    }

    func completeOnboarding(currency: CurrencyCode, calendar: CalendarSystem) {
        updateSettings {
            $0.primaryCurrency = currency
            $0.calendar = calendar
            $0.hasCompletedOnboarding = true
        }
    }

    /// Replaces everything with a backup. Onboarding stays finished.
    @discardableResult
    func restore(_ backup: AppData) -> Bool {
        var restored = backup
        restored.settings.hasCompletedOnboarding = true
        return update { $0 = restored }
    }
}
