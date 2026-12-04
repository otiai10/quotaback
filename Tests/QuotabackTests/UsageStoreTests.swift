import XCTest
@testable import Quotaback

/// Fixes how UsageStore schedules fetches, retries, follows login switches and applies config.json (#49),
/// so the planned split into Poller / SettingsStore / ViewState (#48) can be checked against it.
@MainActor
final class UsageStoreTests: XCTestCase {
    /// A fetch target whose owner, stamp and values the test controls. Counts the fetches it served
    final class Slot: @unchecked Sendable {
        let id: String
        var owner: String?
        var stamp: Date? = t0
        var percent: Double = 10
        var error: Error?
        /// Owner to switch to during each fetch (makes the engine skip the result as a mid-switch read)
        var flipOwnerDuringFetch: [String] = []
        private(set) var fetches = 0

        init(_ id: String, owner: String?) { self.id = id; self.owner = owner }

        var target: PollTarget {
            PollTarget(provider: "claude", id: id, description: id,
                       owner: { self.owner }, ownerStamp: { self.stamp },
                       fetch: {
                           self.fetches += 1
                           if let e = self.error { throw e }
                           if !self.flipOwnerDuringFetch.isEmpty { self.owner = self.flipOwnerDuringFetch.removeFirst() }
                           return FetchedUsage(windows: [window(percent: self.percent, resetsAt: t0 + 3 * day)],
                                               credentialFingerprint: "fp-\(self.owner ?? "?")")
                       })
        }
    }

    /// The test's clock, shared with the store and the engine
    final class Clock: @unchecked Sendable { var now = t0 }

    final class Sleeps: @unchecked Sendable { var requested: [TimeInterval] = [] }

    var dir: URL!
    var configURL: URL { dir.appendingPathComponent("config.json") }
    let clock = Clock()
    let sleeps = Sleeps()
    var slots: [Slot] = []
    var targetLookups = 0

    override func setUpWithError() throws {
        dir = try tempDirectory()
        ActivityLog.url = dir.appendingPathComponent("activity.log")
    }

    override func tearDown() {
        L10n.apply(nil)
    }

    func writeConfig(_ json: String, at time: Date) throws {
        try Data(json.utf8).write(to: configURL)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: configURL.path)
    }

    func makeStore() -> UsageStore {
        var deps = UsageStore.Dependencies()
        deps.configURL = configURL
        deps.logDirectory = dir
        deps.targets = { [unowned self] _ in targetLookups += 1; return slots.map(\.target) }
        let clock = clock, sleeps = sleeps
        deps.now = { clock.now }
        deps.sleep = { sleeps.requested.append($0) }
        deps.runsInBackground = false
        return UsageStore(deps)
    }

    /// Waits until every refresh started so far (including pending ones and retries) has finished
    func settle(_ store: UsageStore) async {
        var seen = -1
        while seen != store.tasksStarted {
            seen = store.tasksStarted
            await store.lastTask?.value
        }
    }

    func advance(_ seconds: TimeInterval) { clock.now += seconds }

    // MARK: - AC-1 regular schedule

    func testFetchesOnlyWhatIsDueEvery15MinutesOr5NearTheLimit() async throws {
        let p = Slot("p", owner: "p@example.com")
        slots = [p]
        let store = makeStore()
        await settle(store)
        XCTAssertEqual(p.fetches, 1, "start fetches everything")

        advance(14 * 60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(p.fetches, 1, "not due before 15 minutes")

        advance(60 - PollSchedule.tick / 2)   // 15 minutes minus half a tick of tolerance
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(p.fetches, 2, "due at 15 minutes, with half a tick of tolerance")

        p.percent = 75
        advance(15 * 60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(p.fetches, 3)
        advance(4 * 60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(p.fetches, 3, "not due before 5 minutes")
        advance(60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(p.fetches, 4, "a limit window at 70% or more is fetched every 5 minutes")
    }

    func testLocationsAreRediscoveredOnlyWhenSomethingIsDue() async throws {
        slots = [Slot("p", owner: "p@example.com")]
        let store = makeStore()
        await settle(store)
        let lookups = targetLookups
        advance(60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(targetLookups, lookups, "nothing due, no rediscovery")
        advance(15 * 60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertGreaterThan(targetLookups, lookups)
    }

    // MARK: - AC-2 interval counts from the last attempt

    func testIntervalCountsFromTheLastAttemptWhateverItsResult() async throws {
        let p = Slot("p", owner: "p@example.com")
        p.error = UsageError.http(500, "boom")
        slots = [p]
        let store = makeStore()
        await settle(store)
        XCTAssertEqual(p.fetches, 1)
        advance(10 * 60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(p.fetches, 1, "a failed attempt still starts the 15 minutes")
        advance(5 * 60)
        await store.refreshDue(reason: "timer"); await settle(store)
        XCTAssertEqual(p.fetches, 2)
    }

    // MARK: - AC-3 serialized fetches and retries after a skip

    func testRequestsDuringAFetchRunRightAfterIt() async throws {
        let p = Slot("p", owner: "p@example.com")
        slots = [p]
        let store = makeStore()          // start: refreshing
        store.refreshAll(reason: "manual")   // asked while the start fetch runs
        XCTAssertTrue(store.refreshing)
        await settle(store)
        XCTAssertEqual(p.fetches, 2, "the queued request runs once the first finishes")
        XCTAssertFalse(store.refreshing)
    }

    func testSkippedTargetsAreRetriedAfter5And35Seconds() async throws {
        let p = Slot("p", owner: "p@example.com")
        // The owner changes during every fetch, so each result is skipped as a mid-switch read
        p.flipOwnerDuringFetch = ["w@example.com", "p@example.com", "w@example.com"]
        slots = [p]
        let store = makeStore()
        await settle(store)
        XCTAssertEqual(sleeps.requested, [5, UsageEngine.conflictSettle + 5])
        XCTAssertEqual(p.fetches, 3, "the first attempt and two retries, then it stops")
    }

    // MARK: - AC-4 explicit refresh vs panel open

    func testRefreshFetchesEverythingButOpeningThePanelOnlyWhatIsDue() async throws {
        let p = Slot("p", owner: "p@example.com"), c = Slot("c", owner: "c@example.com")
        slots = [p, c]
        let store = makeStore()
        await settle(store)
        let before = (p.fetches, c.fetches)

        advance(60)
        await store.panelOpened().value; await settle(store)
        XCTAssertEqual(p.fetches, before.0, "opening the panel follows the schedule")
        XCTAssertEqual(c.fetches, before.1)

        store.refreshAll(reason: "manual"); await settle(store)
        XCTAssertEqual(p.fetches, before.0 + 1, "Refresh ignores the schedule")
        XCTAssertEqual(c.fetches, before.1 + 1)
    }

    // MARK: - AC-5 login switches

    func testOnlyAnOwnerChangeTriggersASwitchFetchForThatTarget() async throws {
        let p = Slot("p", owner: "p@example.com"), c = Slot("c", owner: "c@example.com")
        slots = [p, c]
        let store = makeStore()
        await settle(store)
        let before = (p.fetches, c.fetches)

        // The start fetch already noted each owner and stamp, so a check with nothing changed fetches nothing
        await store.checkSwitch(); await settle(store)
        XCTAssertEqual(p.fetches, before.0)
        XCTAssertEqual(c.fetches, before.1)

        p.stamp = t0 + 10   // .claude.json rewritten, same owner
        await store.checkSwitch(); await settle(store)
        XCTAssertEqual(p.fetches, before.0, "an mtime-only change doesn't fetch")
        XCTAssertEqual(sleeps.requested, [])

        p.stamp = t0 + 20; p.owner = "w@example.com"
        await store.checkSwitch(); await settle(store)
        XCTAssertEqual(p.fetches, before.0 + 1, "an owner change fetches that target")
        XCTAssertEqual(c.fetches, before.1, "and only that one")
        XCTAssertEqual(sleeps.requested, [UsageStore.switchDebounce], "after waiting for the credentials to catch up")
    }

    // MARK: - AC-6 config.json changes

    func testBrokenConfigKeepsThePreviousSettingsAndShowsAnError() async throws {
        try writeConfig(#"{"accounts": [{"email": "p@example.com", "label": "P"}]}"#, at: t0)
        let p = Slot("p", owner: "p@example.com")
        slots = [p]
        let store = makeStore()
        await settle(store)
        let config = store.config

        try writeConfig(#"{"accounts": [{"email": "p@example.com""#, at: t0 + 1)
        store.configMaybeChanged()
        XCTAssertEqual(store.config, config)
        XCTAssertNotNil(store.configError)

        try writeConfig(#"{"sources": "oops", "accounts": []}"#, at: t0 + 2)
        store.configMaybeChanged()
        XCTAssertEqual(store.config, config, "a malformed provider setting is rejected like broken JSON")
        XCTAssertNotNil(store.configError)

        try writeConfig(#"{"accounts": [{"email": "p@example.com", "label": "P"}]}"#, at: t0 + 3)
        store.configMaybeChanged()
        XCTAssertNil(store.configError, "fixing the file clears the error")
    }

    func testDisplayOnlyChangesDontRefetchButLanguageAndAccountsDo() async throws {
        try writeConfig(#"{"accounts": [{"email": "p@example.com", "label": "P"}]}"#, at: t0)
        let p = Slot("p", owner: "p@example.com")
        slots = [p]
        let store = makeStore()
        await settle(store)
        var fetches = p.fetches

        try writeConfig(#"{"accounts": [{"email": "p@example.com", "label": "Personal", "emoji": "🏈"}]}"#, at: t0 + 1)
        store.configMaybeChanged(); await settle(store)
        XCTAssertEqual(store.config.accounts.first?.label, "Personal")
        XCTAssertEqual(p.fetches, fetches, "labels and emoji only redraw")

        try writeConfig(#"{"language": "ja", "accounts": [{"email": "p@example.com", "label": "Personal", "emoji": "🏈"}]}"#, at: t0 + 2)
        store.configMaybeChanged(); await settle(store)
        XCTAssertEqual(p.fetches, fetches + 1, "a language change refetches (errors are worded at fetch time)")
        fetches = p.fetches

        try writeConfig(#"{"language": "ja", "accounts": [{"email": "p@example.com"}, {"email": "w@example.com"}]}"#, at: t0 + 3)
        store.configMaybeChanged(); await settle(store)
        XCTAssertEqual(p.fetches, fetches + 1, "an account change restarts and refetches")
    }

    func testAMissingConfigMidSaveIsIgnored() async throws {
        try writeConfig(#"{"accounts": [{"email": "p@example.com", "label": "P"}]}"#, at: t0)
        slots = [Slot("p", owner: "p@example.com")]
        let store = makeStore()
        await settle(store)
        try FileManager.default.removeItem(at: configURL)
        store.configMaybeChanged()
        XCTAssertNil(store.configError)
        XCTAssertEqual(store.config.accounts.first?.label, "P")
    }

    // MARK: - AC-7 observed accounts are written back

    func testObservedAccountsAreAddedToConfigButNotWhileItIsBroken() async throws {
        try writeConfig(#"{"accounts": [{"email": "p@example.com", "label": "P"}]}"#, at: t0)
        let p = Slot("p", owner: "p@example.com"), w = Slot("w", owner: "w@example.com")
        slots = [p, w]
        let store = makeStore()
        await settle(store)
        XCTAssertEqual(store.config.accounts.map(\.email), ["p@example.com", "w@example.com"])
        guard case .success(let written) = AppConfig.read(from: configURL) else { return XCTFail() }
        XCTAssertEqual(written.accounts.map(\.email), ["p@example.com", "w@example.com"])
        XCTAssertEqual(written.accounts.first?.label, "P", "the user's edits are kept")

        // Its own write doesn't count as an outside change
        let fetches = (p.fetches, w.fetches)
        store.configMaybeChanged(); await settle(store)
        XCTAssertEqual(p.fetches, fetches.0)
        XCTAssertEqual(w.fetches, fetches.1)

        // While config.json is broken, nothing is written
        let c = Slot("c", owner: "c@example.com")
        slots.append(c)
        try writeConfig(#"{"accounts": ["#, at: t0 + 5)
        store.configMaybeChanged()
        XCTAssertNotNil(store.configError)
        store.refreshAll(reason: "manual"); await settle(store)
        XCTAssertEqual(c.fetches, 1)
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), #"{"accounts": ["#)
    }
}
