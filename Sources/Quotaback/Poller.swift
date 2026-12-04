import Foundation

/// When and what to fetch: the regular schedule, the "Refresh" menu, opening the panel, login switches,
/// one fetch at a time with requests queued behind it, and retries after a skip (#48, #52).
/// Main-actor class rather than an actor so a request marks the fetch as running the moment it is made
@MainActor
final class Poller {
    /// Interval for checking login switches. Only looks at the mtime of `.claude.json` and reads it only when it changed
    static let switchCheckInterval: TimeInterval = 2
    /// Delay between detecting a switch and fetching (lets the credential write catch up)
    static let switchDebounce: TimeInterval = 1
    /// Retries (seconds later) after skipping mid-switch. The second one comes after the mix-up check settles
    static let retryDelays: [TimeInterval] = [5, UsageEngine.conflictSettle + 5]

    private let engine: UsageEngine
    /// The fetch targets for the current settings (rediscovers locations each time)
    private let discover: @MainActor () -> [PollTarget]
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    /// Runs after each batch of fetches (write observed accounts back, redraw)
    private let afterRefresh: @MainActor () async -> Void

    private var targets: [PollTarget] = []
    /// Target → when it was last sent to the engine (any reason). Drives `PollSchedule`
    private var lastAttempt: [String: Date] = [:]
    /// Targets asked for while a refresh was running; fetched right after it
    private var pending: [PollTarget] = []
    private var tickTimer: Timer?
    private var switchTimer: Timer?

    /// Whether a fetch is running. Reported to `onRefreshing` (the panel's spinner and the disabled "Refresh")
    private(set) var refreshing = false {
        didSet { if refreshing != oldValue { onRefreshing(refreshing) } }
    }
    private let onRefreshing: @MainActor (Bool) -> Void

    /// The latest refresh task (for tests to wait on) and how many have been started
    private(set) var lastTask: Task<Void, Never>?
    private(set) var tasksStarted = 0

    init(engine: UsageEngine, discover: @escaping @MainActor () -> [PollTarget],
         now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (TimeInterval) async -> Void,
         afterRefresh: @escaping @MainActor () async -> Void, onRefreshing: @escaping @MainActor (Bool) -> Void) {
        self.engine = engine
        self.discover = discover
        self.now = now
        self.sleep = sleep
        self.afterRefresh = afterRefresh
        self.onRefreshing = onRefreshing
    }

    /// Starts over (at launch and when the settings change what to fetch): fetches everything,
    /// then, when `scheduling`, keeps the regular schedule and the switch check running
    func start(scheduling: Bool) {
        targets = discover()
        tickTimer?.invalidate()
        switchTimer?.invalidate()
        refreshAll(reason: "start")
        guard scheduling else { return }
        tickTimer = Timer.scheduledTimer(withTimeInterval: PollSchedule.tick, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshDue(reason: "timer") }
        }
        switchTimer = Timer.scheduledTimer(withTimeInterval: Self.switchCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkSwitch() }
        }
    }

    /// When the panel opens: check for a switch now, and fetch what is due without waiting for the next tick.
    /// Opening the panel is not an explicit fetch, so it follows `PollSchedule` (the "Refresh" menu doesn't)
    func panelOpened() -> Task<Void, Never> {
        Task {
            await checkSwitch(reason: "panel")
            await refreshDue(reason: "panel")
        }
    }

    /// Fetches the targets whose `PollSchedule` interval has passed since their last attempt.
    /// When anything is due, also rediscovers locations (e.g. a newly added `CLAUDE_CONFIG_DIR`); new ones are due at once
    func refreshDue(reason: String) async {
        guard !(await dueTargets(targets)).isEmpty else { return }
        targets = discover()
        refresh(await dueTargets(targets), reason: reason)
    }

    private func dueTargets(_ list: [PollTarget]) async -> [PollTarget] {
        let now = now()
        var due: [PollTarget] = []
        for t in list {
            guard let last = lastAttempt[t.id] else { due.append(t); continue }
            // Half a tick of tolerance so a 15-minute interval isn't pushed to 15.5 by timer jitter
            if now.timeIntervalSince(last) >= (await engine.pollInterval(t, now: now)) - PollSchedule.tick / 2 {
                due.append(t)
            }
        }
        return due
    }

    /// Fetches all targets now (start, the "Refresh" menu, a language change). Also rediscovers locations
    func refreshAll(reason: String = "manual") {
        targets = discover()
        refresh(targets, reason: reason)
    }

    /// - Parameter attempt: how many times targets skipped mid-switch have been retried
    private func refresh(_ list: [PollTarget], reason: String, attempt: Int = 0) {
        guard !list.isEmpty else { return }
        // If called while fetching, fetch these right after it
        guard !refreshing else {
            pending += list.filter { t in !pending.contains { $0.id == t.id } }
            return
        }
        refreshing = true
        let started = now()
        for t in list { lastAttempt[t.id] = started }
        tasksStarted += 1
        lastTask = Task {
            let reports = await engine.refresh(list, reason: reason, now: now)
            await afterRefresh()
            refreshing = false
            if !pending.isEmpty {
                let next = pending
                pending = []
                refresh(next, reason: "pending")
            }
            let skipped = reports.compactMap { r -> PollTarget? in
                if case .skipped = r.outcome { return r.target }
                return nil
            }
            if !skipped.isEmpty && attempt < Self.retryDelays.count {
                await sleep(Self.retryDelays[attempt])
                refresh(skipped, reason: "retry", attempt: attempt + 1)
            }
        }
    }

    /// Immediately fetches only the targets whose login switched
    func checkSwitch(reason: String = "switch") async {
        let changed = await engine.changedTargets(targets)
        guard !changed.isEmpty else { return }
        await sleep(Self.switchDebounce)
        refresh(changed, reason: reason)
    }
}
