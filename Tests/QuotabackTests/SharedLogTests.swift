import XCTest
@testable import Quotaback

/// The app and `--once` are separate processes writing the same files: neither loses the other's records (#53)
final class SharedLogTests: XCTestCase {
    let p = AccountKey(provider: "claude", account: "p@example.com")
    let w = AccountKey(provider: "claude", account: "w@example.com")
    let c = AccountKey(provider: "codex", account: "c@example.com")

    func batch(_ key: AccountKey, at time: Date, percent: Double, resetsAt: Date = t0 + 3 * day) -> ObservationBatch {
        ObservationBatch(account: key, observedAt: time, source: "test",
                         windows: [window(percent: percent, resetsAt: resetsAt)])
    }

    func historyOnDisk(_ dir: URL) -> [ObservationBatch] {
        ObservationLog.load(directory: dir, now: t0 + day).history
    }

    // AC-1
    func testLatestKeepsBothProcessesNewestAndTheAppTakesItIn() throws {
        let dir = try tempDirectory()
        var app = ObservationLog.load(directory: dir, now: t0)
        app.record(batch(p, at: t0, percent: 10))

        var once = ObservationLog.load(directory: dir, now: t0 + 60)   // --once starts after the app's first record
        once.record(batch(c, at: t0 + 60, percent: 5))

        app.record(batch(p, at: t0 + 120, percent: 12))
        let onDisk = ObservationLog.load(directory: dir, now: t0 + 180).latest
        XCTAssertEqual(onDisk[p]?.windows.first?.percent, 12)
        XCTAssertEqual(onDisk[c]?.windows.first?.percent, 5, "--once's account survives the app's next save")
        XCTAssertEqual(app.latest[c]?.observedAt, t0 + 60, "and the app now knows it (the panel shows it)")
    }

    // AC-2
    func testTheLaterObservationWinsNotTheLaterWrite() throws {
        let dir = try tempDirectory()
        var app = ObservationLog.load(directory: dir, now: t0)
        var once = ObservationLog.load(directory: dir, now: t0)
        once.record(batch(c, at: t0 + 600, percent: 30))
        // The app writes later, but its value was observed earlier (e.g. a Codex log record)
        app.record(batch(c, at: t0 + 300, percent: 20))
        XCTAssertEqual(ObservationLog.load(directory: dir, now: t0 + 700).latest[c]?.observedAt, t0 + 600)
        XCTAssertEqual(app.latest[c]?.windows.first?.percent, 30)

        // The other way round too: --once can't overwrite the app's newer value
        app.record(batch(c, at: t0 + 900, percent: 40))
        once.record(batch(c, at: t0 + 800, percent: 35))
        XCTAssertEqual(ObservationLog.load(directory: dir, now: t0 + 1000).latest[c]?.observedAt, t0 + 900)
    }

    // AC-3
    func testOnceHistoryLinesSurviveTheAppRewritingAndAreSummarized() throws {
        let dir = try tempDirectory()
        var app = ObservationLog.load(directory: dir, now: t0)
        app.record(batch(p, at: t0, percent: 10))

        var once = ObservationLog.load(directory: dir, now: t0 + 60)
        once.record(batch(c, at: t0 + 60, percent: 5, resetsAt: t0 + hour))
        once.record(batch(c, at: t0 + 120, percent: 7, resetsAt: t0 + hour))

        // The app rewrites history (a retract of another account) and rebuilds the summaries after the reset
        app.record(batch(w, at: t0 + 200, percent: 50))
        app.retract(of: w, from: t0 + 200, now: t0 + 2 * hour)
        let lines = historyOnDisk(dir)
        XCTAssertEqual(lines.filter { $0.account == c }.map(\.observedAt), [t0 + 60, t0 + 120],
                       "--once's lines are still in observations.jsonl")
        XCTAssertTrue(lines.contains { $0.account == p })
        let summary = app.cycles.first { $0.account == c }
        XCTAssertEqual(summary?.finalPercent, 7, "and its closed cycle is summarized from them")
        XCTAssertEqual(ObservationLog.load(directory: dir, now: t0 + 2 * hour).cycles.filter { $0.account == c }.count, 1)
    }

    func testRebuildingKeepsOnceCycleRowsWithoutDuplicates() throws {
        let dir = try tempDirectory()
        var app = ObservationLog.load(directory: dir, now: t0)
        var once = ObservationLog.load(directory: dir, now: t0)
        once.record(batch(c, at: t0, percent: 5, resetsAt: t0 + hour))
        once.record(batch(c, at: t0 + 2 * hour, percent: 1, resetsAt: t0 + 6 * hour))   // closes the first cycle
        XCTAssertEqual(once.cycles.count, 1)

        XCTAssertEqual(app.rebuildCycles(now: t0 + 3 * hour), 1, "the app's rebuild includes --once's cycle, once")
        XCTAssertEqual(ObservationLog.load(directory: dir, now: t0 + 3 * hour).cycles.count, 1)
    }

    // AC-4
    func testRetractedRowsDontComeBackAndFileOnlyMixUpsAreRemoved() throws {
        let dir = try tempDirectory()
        var app = ObservationLog.load(directory: dir, now: t0)
        app.record(batch(w, at: t0, percent: 20))                  // W's own value
        app.record(batch(w, at: t0 + 600, percent: 61))            // mix-up: P's value recorded as W

        // Meanwhile --once also recorded the mix-up (same credentials, same wrong owner)
        var once = ObservationLog.load(directory: dir, now: t0 + 650)
        once.record(batch(w, at: t0 + 700, percent: 62))

        app.retract(of: w, from: t0 + 600, now: t0 + 800)
        XCTAssertEqual(app.latest[w]?.observedAt, t0, "back to W's own value")
        let reloaded = ObservationLog.load(directory: dir, now: t0 + 800)
        XCTAssertEqual(reloaded.latest[w]?.observedAt, t0, "latest.json doesn't bring the mix-up back")
        XCTAssertEqual(reloaded.history.filter { $0.account == w }.map(\.observedAt), [t0],
                       "the file-only mix-up from --once is gone too")

        // A later save by the app doesn't bring it back either
        app.record(batch(p, at: t0 + 900, percent: 64))
        XCTAssertEqual(ObservationLog.load(directory: dir, now: t0 + 900).latest[w]?.observedAt, t0)
    }

    /// Times recorded in this process have fractions of a second; stored ones don't. A retract must not
    /// duplicate this session's history lines because of that
    func testRetractDoesntDuplicateThisSessionsLines() throws {
        let dir = try tempDirectory()
        var app = ObservationLog.load(directory: dir, now: t0)
        app.record(batch(p, at: t0 + 0.7, percent: 10))
        app.record(batch(p, at: t0 + 600.3, percent: 11))
        app.record(batch(w, at: t0 + 700.5, percent: 50))
        app.retract(of: w, from: t0 + 700, now: t0 + 800)
        XCTAssertEqual(app.history.filter { $0.account == p }.count, 2)
        XCTAssertEqual(ObservationLog.load(directory: dir, now: t0 + 800).history.filter { $0.account == p }.count, 2)
    }

    /// A mix-up only --once wrote to latest.json (the app's own latest for that account is older) is removed too
    func testRetractRemovesAMixUpOnlyInTheLatestFile() throws {
        let dir = try tempDirectory()
        var app = ObservationLog.load(directory: dir, now: t0)
        app.record(batch(w, at: t0, percent: 20))
        var once = ObservationLog.load(directory: dir, now: t0 + 650)
        once.record(batch(w, at: t0 + 700, percent: 62))

        app.retract(of: w, from: t0 + 600, now: t0 + 800)
        app.record(batch(p, at: t0 + 900, percent: 64))
        XCTAssertEqual(ObservationLog.load(directory: dir, now: t0 + 900).latest[w]?.observedAt, t0)
        XCTAssertEqual(app.latest[w]?.observedAt, t0)
    }
}
