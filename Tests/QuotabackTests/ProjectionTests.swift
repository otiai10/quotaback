import XCTest
@testable import Quotaback

/// What the panel and the menu bar show, from stored observations alone (#50)
final class ProjectionTests: XCTestCase {
    let p = AccountKey(provider: "claude", account: "me@home.example")
    let w = AccountKey(provider: "claude", account: "me@work.example")
    let x = AccountKey(provider: "codex", account: "x@example.com")

    func log(_ batches: [ObservationBatch]) throws -> ObservationLog {
        var log = ObservationLog(directory: try tempDirectory())
        for b in batches { log.record(b) }
        return log
    }

    func batch(_ key: AccountKey, at time: Date, _ windows: [WindowObservation]) -> ObservationBatch {
        ObservationBatch(account: key, observedAt: time, source: "test", windows: windows)
    }

    func testOrderLabelsAndTitles() throws {
        let log = try log([batch(x, at: t0, [window(percent: 5, resetsAt: t0 + day)]),
                           batch(w, at: t0, [window(percent: 20, resetsAt: t0 + day)])])
        let config = [AccountConfig(email: p.account, emoji: "🏈"), AccountConfig(email: w.account, label: "Work")]
        let views = Projection.accountViews(config: config, log: log,
                                            status: .init(live: [w], errors: [AccountKey(provider: "claude", account: "?a"): "boom"]),
                                            now: t0 + 60)
        XCTAssertEqual(views.map(\.key.account), ["me@home.example", "me@work.example", "?a", "x@example.com"],
                       "configured accounts in order, then the rest sorted (unknown owners too)")
        XCTAssertEqual(views.map(\.label), ["🏈", "Work", "?", "X"])
        XCTAssertEqual(views[0].title, "🏈 me@home.example", "colliding local parts show the whole address")
        XCTAssertEqual(views[3].title, "x")
        XCTAssertEqual(views[2].menuBarText, "? !", "an error with no value")
        XCTAssertEqual(views[0].menuBarText, "🏈 –", "no value, no error")
    }

    func testFreshLiveValuesAreExactAndOthersAreLowerBounds() throws {
        let log = try log([batch(w, at: t0, [window(percent: 40, resetsAt: t0 + day)]),
                           batch(p, at: t0, [window(percent: 30, resetsAt: t0 + day)])])
        let config = [AccountConfig(email: p.account), AccountConfig(email: w.account)]
        let fresh = Projection.accountViews(config: config, log: log, status: .init(live: [w]), now: t0 + 60)
        XCTAssertEqual(fresh[1].menuBarText, "M 40%", "logged in and recent: exact")
        XCTAssertEqual(fresh[0].menuBarText, "M ≥30%", "not logged in: a lower bound")

        let stale = Projection.accountViews(config: config, log: log, status: .init(live: [w]),
                                            now: t0 + Projection.freshness + 1)
        XCTAssertEqual(stale[1].menuBarText, "M ≥40%", "logged in but older than the freshness window: a lower bound")
    }

    func testRepresentativeTiePrefersTheLaterReset() throws {
        let log = try log([batch(p, at: t0, [window("session", percent: 50, resetsAt: t0 + hour, cadence: .rolling(5 * hour)),
                                             window("weekly_all", percent: 50, resetsAt: t0 + 3 * day)])])
        let views = Projection.accountViews(config: [AccountConfig(email: p.account)], log: log,
                                            status: .init(live: [p]), now: t0 + 60)
        XCTAssertEqual(views[0].representative?.window.key, "weekly_all")
    }

    func testStatusCarriesPausesAndMismatches() throws {
        let log = try log([batch(p, at: t0, [window(percent: 10, resetsAt: t0 + day)])])
        let config = [AccountConfig(email: p.account, label: "P"), AccountConfig(email: w.account, label: "W")]
        let views = Projection.accountViews(config: config, log: log,
                                            status: .init(live: [p], paused: [p: t0 + 300], credentialsOf: [w: p]),
                                            now: t0 + 60)
        XCTAssertEqual(views[0].pausedUntil, t0 + 300)
        XCTAssertEqual(views[1].credentialsOf, "P", "the other account's panel title")
    }

    func testAnalyticsUsesTitlesAndEveryShownWindow() throws {
        let log = try log([batch(p, at: t0, [window(percent: 10, resetsAt: t0 + day)])])
        let views = Projection.accountViews(config: [AccountConfig(email: p.account, label: "P")], log: log,
                                            status: .init(), now: t0 + 60)
        let input = Projection.analytics(views: views, log: log, now: t0 + 60)
        XCTAssertEqual(input.titles[p], "P")
        XCTAssertEqual(input.live.map(\.account), [p])
        XCTAssertEqual(input.live.first?.isLive, false, "accounts not logged in are drawn too, faded")
        XCTAssertEqual(input.title(w), "me", "falls back to the part before @")
    }
}
