import XCTest
@testable import Quotaback

/// The mix-up judgment on its own, with no engine, files or network (#51)
final class AttributionTests: XCTestCase {
    let p = AccountKey(provider: "claude", account: "p@example.com")
    let w = AccountKey(provider: "claude", account: "w@example.com")
    let pReset = t0 + 3 * day   // P's weekly reset
    let wReset = t0 + 5 * day   // W's weekly reset

    func weekly(_ reset: Date, percent: Double = 10) -> [WindowObservation] {
        [window(percent: percent, resetsAt: reset)]
    }

    /// Both accounts recorded before, each with its own weekly reset
    var latest: [AccountKey: ObservationBatch] {
        [p: ObservationBatch(account: p, observedAt: t0, source: "t", windows: weekly(pReset)),
         w: ObservationBatch(account: w, observedAt: t0, source: "t", windows: weekly(wReset))]
    }

    func fetched(_ a: inout Attribution, as key: AccountKey, before: String? = nil, after: String?? = nil,
                 fp: String?, windows: [WindowObservation], at: Date,
                 latest: [AccountKey: ObservationBatch]? = nil) -> Attribution.Verdict {
        let owner = before ?? key.account
        return a.fetched(target: "slot", account: key, ownerBefore: owner, ownerAfter: after ?? owner,
                         fingerprint: fp, windows: windows, observedAt: at, at: at, latest: latest ?? self.latest)
    }

    // MARK: - Verdicts, one row per rule

    func testVerdicts() {
        struct Row { let name: String; let run: (inout Attribution) -> Attribution.Verdict; let expected: Attribution.Verdict }
        let rows: [Row] = [
            Row(name: "RES-1: the owner changed during the fetch",
                run: { self.fetched(&$0, as: self.p, after: .some("w@example.com"), fp: "fp-p", windows: self.weekly(self.pReset), at: t0) },
                expected: .ownerChanged(after: "w@example.com")),
            Row(name: "no fingerprint: recorded as is",
                run: { self.fetched(&$0, as: self.p, fp: nil, windows: self.weekly(self.wReset), at: t0) },
                expected: .record(retract: nil)),
            Row(name: "RES-2: new credentials whose weekly reset is the other account's",
                run: { self.fetched(&$0, as: self.w, fp: "fp-new", windows: self.weekly(self.pReset), at: t0) },
                expected: .resetMatchesOther(self.p)),
            Row(name: "new credentials with this account's own reset",
                run: { self.fetched(&$0, as: self.w, fp: "fp-new", windows: self.weekly(self.wReset), at: t0) },
                expected: .record(retract: nil)),
            Row(name: "a window never observed for this account is no evidence",
                run: { self.fetched(&$0, as: self.w, fp: "fp-new", windows: self.weekly(self.pReset),
                                    at: t0, latest: [self.p: self.latest[self.p]!]) },
                expected: .record(retract: nil)),
        ]
        for row in rows {
            var a = Attribution()
            XCTAssertEqual(row.run(&a), row.expected, row.name)
        }
    }

    func testKnownCredentialsClaimingAnotherOwnerWaitThenRetractTheRun() {
        var a = Attribution()
        // P's credentials, recorded twice as P
        XCTAssertEqual(fetched(&a, as: p, fp: "fp-1", windows: weekly(pReset), at: t0), .record(retract: nil))
        XCTAssertEqual(fetched(&a, as: p, fp: "fp-1", windows: weekly(pReset), at: t0 + 600), .record(retract: nil))
        // The same credentials now claim W (RES-3): skipped until the pairing has lasted conflictSettle
        XCTAssertEqual(fetched(&a, as: w, fp: "fp-1", windows: weekly(pReset), at: t0 + 1000), .credentialsOf(p))
        XCTAssertEqual(fetched(&a, as: w, fp: "fp-1", windows: weekly(pReset),
                               at: t0 + 1000 + Attribution.conflictSettle - 1), .credentialsOf(p))
        // Settled: W is right, and everything recorded for P with these credentials since the first time goes
        XCTAssertEqual(fetched(&a, as: w, fp: "fp-1", windows: weekly(pReset),
                               at: t0 + 1000 + Attribution.conflictSettle),
                       .record(retract: .init(account: p, from: t0)))
        // Only once
        XCTAssertEqual(fetched(&a, as: w, fp: "fp-1", windows: weekly(pReset), at: t0 + 2000), .record(retract: nil))
    }

    // MARK: - Standing skip (RES-4)

    func testStandingSkipHoldsUntilCredentialsOrOwnerChange() {
        var a = Attribution()
        XCTAssertEqual(fetched(&a, as: w, fp: "fp-new", windows: weekly(pReset), at: t0), .resetMatchesOther(p))
        XCTAssertEqual(a.skipWithoutSending(target: "slot", owner: w.account, fingerprint: { "fp-new" }), p)
        XCTAssertNil(a.skipWithoutSending(target: "slot", owner: w.account, fingerprint: { "fp-refreshed" }),
                     "new credentials: send again")
        XCTAssertNil(a.skipWithoutSending(target: "slot", owner: p.account, fingerprint: { "fp-new" }),
                     "another owner: send again")
        XCTAssertNil(a.skipWithoutSending(target: "slot", owner: w.account, fingerprint: { nil }),
                     "credentials that can't be read: send as before")

        a.ownerSwitched(target: "slot")
        XCTAssertNil(a.skipWithoutSending(target: "slot", owner: w.account, fingerprint: { "fp-new" }),
                     "a detected switch forgets it")
    }

    func testStandingSkipIsForgottenByARealFailureOrFetch() {
        var a = Attribution()
        _ = fetched(&a, as: w, fp: "fp-new", windows: weekly(pReset), at: t0)
        a.failed(target: "slot")
        XCTAssertNil(a.skipWithoutSending(target: "slot", owner: w.account, fingerprint: { "fp-new" }))

        _ = fetched(&a, as: w, fp: "fp-new", windows: weekly(pReset), at: t0)
        _ = fetched(&a, as: w, fp: "fp-own", windows: weekly(wReset), at: t0 + 60)
        XCTAssertNil(a.skipWithoutSending(target: "slot", owner: w.account, fingerprint: { "fp-new" }),
                     "the next real fetch replaces it")
    }

    func testCredentialsAreReadOnlyWhenThereIsASkipToCompareWith() {
        let a = Attribution()
        var reads = 0
        XCTAssertNil(a.skipWithoutSending(target: "slot", owner: w.account, fingerprint: { reads += 1; return "fp" }))
        XCTAssertEqual(reads, 0, "no Keychain read before an ordinary fetch")
    }

    // MARK: - #13 replayed through the engine

    /// `.claude.json` says W while the Keychain still holds P's (refreshed) token, for hours (2026-10-11, #13).
    /// Nothing is recorded as W, and once judged, no request is sent until the token or the owner changes
    func testIssue13ReplayRecordsNothingAsTheWrongAccount() async throws {
        ActivityLog.url = try tempDirectory().appendingPathComponent("activity.log")
        let engine = UsageEngine(log: ObservationLog(directory: try tempDirectory()))
        let f = FakeTarget(owner: "p@example.com")
        f.token = "p-token-1"; f.resetsAt = pReset
        await engine.refresh([f.target], now: { t0 })
        f.owner = "w@example.com"; f.token = "w-token"; f.resetsAt = wReset; f.stamp = t0 + 60
        await engine.refresh([f.target], now: { t0 + 120 })            // W logged in properly once
        let wBefore = await engine.log.latest[w]

        // Back on P's account in the Keychain (token refreshed → a new hash), but .claude.json still says W
        f.token = "p-token-2"; f.resetsAt = pReset; f.percent = 55
        let fetchesBefore = f.fetchCount
        for minute in 0..<36 {   // 36 polls 15 minutes apart: 9 hours, far past conflictSettle
            let reports = await engine.refresh([f.target], now: { t0 + 3600 + Double(minute) * 900 })
            guard case .skipped = reports[0].outcome else { return XCTFail("minute \(minute): \(reports[0].outcome)") }
        }
        let wAfter = await engine.log.latest[w]
        XCTAssertEqual(wAfter, wBefore, "P's values were never recorded as W")
        XCTAssertEqual(f.fetchCount, fetchesBefore + 1, "only the first look sent a request")

        let views = await engine.accountViews(config: [], now: t0 + 3600)
        XCTAssertEqual(views.first { $0.key == w }?.credentialsOf, "p", "the panel shows whose credentials they seem to be")
    }
}
