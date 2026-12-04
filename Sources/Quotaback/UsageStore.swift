import Foundation
import SwiftUI

/// For the UI: what the panel and the menu bar show. Fetch timing is `Poller`'s, config.json is `SettingsStore`'s,
/// observing and recording `UsageEngine`'s; this class wires them up and publishes the values (#52)
@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var config: AppConfig
    @Published private(set) var accounts: [AccountView] = []
    /// Data for the Analytics window. Only kept up to date while the window is open
    @Published private(set) var analytics = AnalyticsInput()
    var analyticsVisible = false {
        didSet {
            if analyticsVisible { Task { await updateViews() } } else { analytics = AnalyticsInput() }
        }
    }
    @Published private(set) var refreshing = false
    /// Message when config.json can't be read (keeps running with the previous settings)
    @Published private(set) var configError: String?

    /// What the store reads from and how it keeps time. The defaults are the app's; tests swap them
    struct Dependencies {
        var configURL = AppConfig.path
        var logDirectory = AppConfig.directory
        var targets: @MainActor (AppConfig) -> [PollTarget] = { Providers.targets(config: $0) }
        var now: @Sendable () -> Date = { Date() }
        var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
        /// Timers and the config directory watcher. Off in tests, which drive the store by hand
        var runsInBackground = true
    }

    private let deps: Dependencies
    private let engine: UsageEngine
    private let settings: SettingsStore
    private var poller: Poller!

    /// Interval for recomputing estimates (e.g. passing a reset time) and checking config.json
    static let watchInterval: TimeInterval = 15
    static let switchDebounce = Poller.switchDebounce

    /// The latest refresh task (for tests to wait on) and how many have been started
    var lastTask: Task<Void, Never>? { poller.lastTask }
    var tasksStarted: Int { poller.tasksStarted }

    init(_ deps: Dependencies = Dependencies()) {
        self.deps = deps
        engine = UsageEngine(log: ObservationLog.load(directory: deps.logDirectory, now: deps.now()))
        settings = SettingsStore(url: deps.configURL)
        config = settings.config
        L10n.apply(config.language)
        poller = Poller(engine: engine,
                        discover: { [weak self] in self.map { $0.deps.targets($0.config) } ?? [] },
                        now: deps.now, sleep: deps.sleep,
                        afterRefresh: { [weak self] in
                            await self?.registerObservedAccounts()
                            await self?.updateViews()
                        },
                        onRefreshing: { [weak self] in self?.refreshing = $0 })
        if deps.runsInBackground {
            settings.watch(every: Self.watchInterval,
                           onEdit: { [weak self] in self?.configMaybeChanged() },
                           onTick: { [weak self] in Task { await self?.watch() } })
        }
        start()
    }

    private func start() {
        Task { await updateViews() }
        poller.start(scheduling: deps.runsInBackground)
    }

    /// When the panel opens: check for a switch now, and fetch what is due without waiting for the next tick
    @discardableResult
    func panelOpened() -> Task<Void, Never> { poller.panelOpened() }

    /// Fetches all targets now (the "Refresh" menu)
    func refreshAll(reason: String = "manual") { poller.refreshAll(reason: reason) }

    func refreshDue(reason: String) async { await poller.refreshDue(reason: reason) }

    func checkSwitch(reason: String = "switch") async { await poller.checkSwitch(reason: reason) }

    // MARK: - Applying config.json changes

    /// Applies config.json if it changed. Display-only changes such as labels don't trigger a refetch
    func configMaybeChanged() {
        switch settings.check() {
        case .none:
            return
        case .same:
            configError = nil
        case .unreadable(let message):
            configError = message
        case .changed(let old, let new):
            configError = nil
            let refetch = new.needsRefetch(comparedTo: old)
            // Error messages etc. are built at fetch time, so refetch when the language changes
            let relocalize = new.language != old.language
            L10n.apply(new.language)
            config = new
            if refetch { start() } else if relocalize { refreshAll(reason: "language") } else { Task { await updateViews() } }
        }
    }

    /// Adds observed accounts missing from config.json. Keeps every observed account in the config
    /// so its label can be edited. Fetch targets don't change, so no refetch
    /// `config` mirrors `settings.config`: it is assigned here and in `configMaybeChanged`, the only places it changes
    private func registerObservedAccounts() async {
        if settings.register(await engine.observedAccounts) { config = settings.config }
    }

    func watch() async {
        configMaybeChanged()
        await updateViews()
    }

    private func updateViews() async {
        let now = deps.now()
        accounts = await engine.accountViews(config: config.accounts, now: now)
        if analyticsVisible { analytics = await engine.analytics(views: accounts, now: now) }
    }

    var menuBarTitle: String {
        accounts.map(\.menuBarText).joined(separator: " · ")
    }
}
