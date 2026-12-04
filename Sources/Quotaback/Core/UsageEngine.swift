import Foundation

/// Core of observing, recording and estimating. Used by both the UI (UsageStore) and `--once`.
actor UsageEngine {
    private(set) var log: ObservationLog
    /// Target → the account last observed (= currently logged in)
    private var liveByTarget: [String: AccountKey] = [:]
    /// Target → the last failure (the owner at that time and the message)
    private var errorByTarget: [String: (AccountKey, String)] = [:]
    /// Targets the gate is holding back after a 429 (shown as an orange dot with the last value, not as an error)
    private var pausedByTarget: [String: (AccountKey, Date)] = [:]
    /// Credential hash → the account it was last assigned to (in memory only)
    private var fingerprintOwner: [String: AccountKey] = [:]
    /// Hash that conflicts with its assignment → the newly claimed owner and when it was first seen
    private var conflicts: [String: (owner: AccountKey, since: Date)] = [:]
    /// Account → hash of the credentials its latest batch came from, and when that hash was first recorded
    /// for it (to retract the whole run of a mix-up)
    private var latestFingerprint: [AccountKey: (fp: String, since: Date)] = [:]
    /// Target → a skip because the reset time is another account's: the credentials sent and the owner then.
    /// Until either changes the answer can't change, so no request is sent (#32). Memory only
    private var standingSkip: [String: (fp: String, owner: String?, other: AccountKey)] = [:]
    /// Target → skipped because the credentials seem to be another account's: the owner then and that account.
    /// Shown as a violet ring on the login mark (#29), not as "not logged in"
    private var mismatchByTarget: [String: (owner: AccountKey, other: AccountKey)] = [:]

    /// How long a conflict must persist before it counts as a real owner change.
    /// Whichever of the owner info and the credentials `/login` writes first, both should be in place by then
    static let conflictSettle: TimeInterval = 30
    /// How long after an observation a logged-in account's value still counts as current (exact)
    static let freshness = Projection.freshness
    /// Target → the owner last checked and the mtime of its source (for switch detection)
    private var knownOwner: [String: String?] = [:]
    private var knownStamp: [String: Date?] = [:]

    init(log: ObservationLog) {
        self.log = log
    }

    enum Outcome {
        case recorded(ObservationBatch)
        /// Fetched, but not recorded because the owner couldn't be confirmed
        case skipped(String)
        case failed(String)
        /// The owner is known but there was no new observation
        case unchanged(String)

        var summary: String {
            switch self {
            case .recorded(let b): return "recorded \(b.windows.map { "\($0.key)=\(Int($0.percent))" }.joined(separator: ","))"
            case .skipped(let m): return "skipped: \(m)"
            case .failed(let m): return "failed: \(m)"
            case .unchanged(let m): return "unchanged: \(m)"
            }
        }
    }

    struct Report {
        let target: PollTarget
        let owner: String?
        let outcome: Outcome
    }

    // MARK: - Refresh

    @discardableResult
    func refresh(_ targets: [PollTarget], reason: String = "",
                 now: @Sendable () -> Date = { Date() }) async -> [Report] {
        var reports: [Report] = []
        for t in targets {
            let r = await refresh(t, now: now)
            ActivityLog.write("refresh\(reason.isEmpty ? "" : "(\(reason))") \(t.description) owner=\(r.owner ?? "?") → \(r.outcome.summary)")
            reports.append(r)
        }
        // Cycles of accounts that aren't logged in close by time alone
        log.summarizeClosedCycles(now: now())
        return reports
    }

    private func refresh(_ t: PollTarget, now: () -> Date) async -> Report {
        knownStamp[t.id] = t.ownerStamp()
        let before = t.owner()
        knownOwner[t.id] = before
        let key = AccountKey(provider: t.provider, account: before ?? "?\(t.description)")

        // Kept across gate pauses; replaced by whatever the next real fetch says
        if let s = standingSkip[t.id], s.owner == before, let fp = t.credentialFingerprint?(), fp == s.fp {
            liveByTarget[t.id] = nil
            mismatchByTarget[t.id] = (key, s.other)
            return Report(target: t, owner: before, outcome: .skipped(L10n.resetMatchesOtherNotSent(s.other.account)))
        }

        do {
            let fetched = try await t.fetch()
            standingSkip[t.id] = nil

            // Avoid mix-ups during a login switch (the owner info and the credentials are updated separately)
            let after = t.owner()
            guard after == before else {
                knownOwner[t.id] = after
                liveByTarget[t.id] = nil
                mismatchByTarget[t.id] = nil
                return Report(target: t, owner: before, outcome: .skipped(L10n.ownerChanged(before ?? "?", after ?? "?")))
            }
            let at = now()
            let observedAt = fetched.asOf ?? at
            if let fp = fetched.credentialFingerprint {
                // Credentials not yet tied to anyone (e.g. refreshed since last seen): if the weekly reset time is
                // another account's rather than this one's, they are probably still that account's. Not tied on skip
                if fingerprintOwner[fp] == nil, let other = foreignCycleOwner(fetched.windows, for: key, now: at) {
                    liveByTarget[t.id] = nil
                    standingSkip[t.id] = (fp, before, other)
                    mismatchByTarget[t.id] = (key, other)
                    return Report(target: t, owner: before, outcome: .skipped(L10n.resetMatchesOther(other.account)))
                }
                if let prev = fingerprintOwner[fp], prev != key {
                    // The same credentials now claim a different owner. This may be mid-switch, so skip for now;
                    // if the pairing persists, accept the new owner (independent of write order)
                    guard let c = conflicts[fp], c.owner == key,
                          at.timeIntervalSince(c.since) >= Self.conflictSettle else {
                        if conflicts[fp]?.owner != key { conflicts[fp] = (key, at) }
                        liveByTarget[t.id] = nil
                        mismatchByTarget[t.id] = (key, prev)
                        return Report(target: t, owner: before,
                                      outcome: .skipped(L10n.tokenBelongsTo(prev.account)))
                    }
                    // What was recorded for the previous owner with these credentials was actually this account's → retract it all
                    if let l = latestFingerprint[prev], l.fp == fp {
                        log.retract(of: prev, from: l.since)
                        t.rawResponses?.discard(account: prev.account)
                        latestFingerprint[prev] = nil
                    }
                    conflicts[fp] = nil
                }
                fingerprintOwner[fp] = key
                if latestFingerprint[key]?.fp != fp { latestFingerprint[key] = (fp, observedAt) }
            }

            let batch = ObservationBatch(account: key, observedAt: observedAt, source: t.description,
                                         windows: fetched.windows)
            log.record(batch)
            // Only now is it known whose response this is (an unknown owner gets no account-named copy)
            if let raw = fetched.raw, !key.account.hasPrefix("?") { t.rawResponses?.confirm(raw, account: key.account) }
            liveByTarget[t.id] = key
            errorByTarget[t.id] = nil
            pausedByTarget[t.id] = nil
            mismatchByTarget[t.id] = nil
            return Report(target: t, owner: before, outcome: .recorded(batch))
        } catch UsageError.deferred(let until, let limited) {
            // Waiting is not an auth failure: the state is kept only while the confirmed owner is the same
            if liveByTarget[t.id] != key { liveByTarget[t.id] = nil }
            if errorByTarget[t.id]?.0 != key { errorByTarget[t.id] = nil }
            if mismatchByTarget[t.id]?.owner != key { mismatchByTarget[t.id] = nil }
            if limited { pause(t, key, until) }
            return Report(target: t, owner: before, outcome: .unchanged(L10n.usageDeferred(until, rateLimited: limited)))
        } catch UsageError.rateLimited(let until, let retryAfter) {
            // The server said 429. Logged once here; the panel just shows the pause with the last value
            if liveByTarget[t.id] != key { liveByTarget[t.id] = nil }
            if mismatchByTarget[t.id]?.owner != key { mismatchByTarget[t.id] = nil }
            pause(t, key, until)
            return Report(target: t, owner: before, outcome: .unchanged(L10n.rateLimited(until, retryAfter: retryAfter)))
        } catch UsageError.noObservation(let message) {
            // Logged in but no new value. The previous observation is stale, so it shows as a lower bound
            liveByTarget[t.id] = key
            errorByTarget[t.id] = nil
            pausedByTarget[t.id] = nil
            mismatchByTarget[t.id] = nil
            return Report(target: t, owner: before, outcome: .unchanged(message))
        } catch {
            standingSkip[t.id] = nil
            liveByTarget[t.id] = nil
            mismatchByTarget[t.id] = nil
            errorByTarget[t.id] = (key, error.localizedDescription)
            pausedByTarget[t.id] = nil
            return Report(target: t, owner: before, outcome: .failed(error.localizedDescription))
        }
    }

    /// A pause supersedes any earlier error for the target: the last value is shown with a quiet note instead
    private func pause(_ t: PollTarget, _ key: AccountKey, _ until: Date) {
        errorByTarget[t.id] = nil
        pausedByTarget[t.id] = (key, until)
    }

    /// Another account (same provider) whose next weekly reset the fetched windows share to the minute,
    /// while it differs from this account's own expected reset (projected over the cadence once passed).
    /// Windows this account has never observed are no evidence either way
    private func foreignCycleOwner(_ windows: [WindowObservation], for key: AccountKey, now: Date) -> AccountKey? {
        func expectedReset(_ account: AccountKey, _ w: WindowObservation) -> Date? {
            log.latest[account]?.windows.first { $0.key == w.key }.flatMap { Estimator.nextReset($0, now: now).date }
        }
        let others = log.latest.keys
            .filter { $0.provider == key.provider && $0 != key && !$0.account.hasPrefix("?") }
            .sorted()
        for w in windows {
            guard case .fixed = w.cadence, let r = w.resetsAt,
                  let mine = expectedReset(key, w), !ObservationLog.sameCycle(r, mine) else { continue }
            if let other = others.first(where: { o in
                expectedReset(o, w).map { ObservationLog.sameCycle(r, $0) } ?? false
            }) { return other }
        }
        return nil
    }

    /// Targets whose source mtime changed and whose owner changed (= the login was switched)
    func changedTargets(_ targets: [PollTarget]) -> [PollTarget] {
        targets.filter { t in
            let stamp = t.ownerStamp()
            if let known = knownStamp[t.id], known == stamp { return false }
            knownStamp[t.id] = stamp
            let owner = t.owner()
            defer { knownOwner[t.id] = owner }
            guard let known = knownOwner[t.id] else { return true }
            if known != owner {
                standingSkip[t.id] = nil
                mismatchByTarget[t.id] = nil
                ActivityLog.write("switch \(t.description) \(known ?? "?") → \(owner ?? "?")")
                return true
            }
            return false
        }
    }

    // MARK: - Views

    /// For the Analytics window: cycle summaries and the current cycle of logged-in accounts (`views` from `accountViews`)
    func analytics(views: [AccountView], now: Date = Date()) -> AnalyticsInput {
        Projection.analytics(views: views, log: log, now: now)
    }

    /// Accounts observed so far (used to add them to config.json)
    var observedAccounts: [AccountKey] { log.latest.keys.sorted() }

    /// How long after the last attempt `t` is due again, judged by its current owner's latest values
    func pollInterval(_ t: PollTarget, now: Date = Date()) -> TimeInterval {
        let batch = t.owner().flatMap { log.latest[AccountKey(provider: t.provider, account: $0)] }
        return PollSchedule.interval(after: batch, now: now)
    }

    /// For display: configured accounts (in order) + accounts found through observations or errors
    func accountViews(config: [AccountConfig], now: Date = Date()) -> [AccountView] {
        var status = Projection.Status(live: Set(liveByTarget.values))
        for (key, msg) in errorByTarget.values { status.errors[key] = msg }
        // A pause that has already expired disappears on its own rather than lingering until the next tick
        for (key, until) in pausedByTarget.values where until > now { status.paused[key] = until }
        for (key, other) in mismatchByTarget.values { status.credentialsOf[key] = other }
        return Projection.accountViews(config: config, log: log, status: status, now: now)
    }
}
