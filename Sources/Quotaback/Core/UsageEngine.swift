import Foundation

/// Core of observing, recording and estimating. Used by both the UI (UsageStore) and `--once`.
actor UsageEngine {
    private(set) var log: ObservationLog
    /// Whose observation a fetch is (mix-up prevention). Memory only
    private var attribution = Attribution()
    /// Logged in / error / pause / suspected mix-up per target, for what the panel shows. Memory only
    private var states = TargetStates()

    static let conflictSettle = Attribution.conflictSettle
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

        // Kept across gate pauses; replaced by whatever the next real fetch says (#32)
        if let other = attribution.skipWithoutSending(target: t.id, owner: before, fingerprint: { t.credentialFingerprint?() }) {
            states.suspected(t.id, key, credentialsOf: other)
            return Report(target: t, owner: before, outcome: .skipped(L10n.resetMatchesOtherNotSent(other.account)))
        }

        let fetched: FetchedUsage
        do {
            fetched = try await t.fetch()
        } catch UsageError.deferred(let until, let limited) {
            states.deferred(t.id, key, pausedUntil: limited ? until : nil)
            return Report(target: t, owner: before, outcome: .unchanged(L10n.usageDeferred(until, rateLimited: limited)))
        } catch UsageError.rateLimited(let until, let retryAfter) {
            // The server said 429. Logged once here; the panel just shows the pause with the last value
            states.rateLimited(t.id, key, until: until)
            return Report(target: t, owner: before, outcome: .unchanged(L10n.rateLimited(until, retryAfter: retryAfter)))
        } catch UsageError.noObservation(let message) {
            // Logged in but no new value. The previous observation is stale, so it shows as a lower bound
            states.noObservation(t.id, key)
            return Report(target: t, owner: before, outcome: .unchanged(message))
        } catch {
            attribution.failed(target: t.id)
            states.failed(t.id, key, error.localizedDescription)
            return Report(target: t, owner: before, outcome: .failed(error.localizedDescription))
        }

        // From here to the end there is no suspension point: the verdict, the retraction, the record, the raw
        // response and the panel state change together, so nothing can read a state in between (#51)
        let after = t.owner()
        let at = now()
        let observedAt = fetched.asOf ?? at
        let verdict = attribution.fetched(target: t.id, account: key, ownerBefore: before, ownerAfter: after,
                                          fingerprint: fetched.credentialFingerprint, windows: fetched.windows,
                                          observedAt: observedAt, at: at, latest: log.latest)
        switch verdict {
        case .ownerChanged(let after):
            // Mid-switch: the owner info and the credentials are updated separately
            knownOwner[t.id] = after
            states.ownerChanged(t.id)
            return Report(target: t, owner: before, outcome: .skipped(L10n.ownerChanged(before ?? "?", after ?? "?")))
        case .resetMatchesOther(let other):
            states.suspected(t.id, key, credentialsOf: other)
            return Report(target: t, owner: before, outcome: .skipped(L10n.resetMatchesOther(other.account)))
        case .credentialsOf(let previous):
            states.suspected(t.id, key, credentialsOf: previous)
            return Report(target: t, owner: before, outcome: .skipped(L10n.tokenBelongsTo(previous.account)))
        case .record(let retract):
            if let r = retract {
                // What was recorded for the previous owner with these credentials was actually this account's
                log.retract(of: r.account, from: r.from)
                t.rawResponses?.discard(account: r.account.account)
            }
            let batch = ObservationBatch(account: key, observedAt: observedAt, source: t.description,
                                         windows: fetched.windows)
            log.record(batch)
            // Only now is it known whose response this is (an unknown owner gets no account-named copy)
            if let raw = fetched.raw, !key.account.hasPrefix("?") { t.rawResponses?.confirm(raw, account: key.account) }
            states.recorded(t.id, key)
            return Report(target: t, owner: before, outcome: .recorded(batch))
        }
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
                attribution.ownerSwitched(target: t.id)
                states.ownerSwitched(t.id)
                ActivityLog.write("switch \(t.description) \(known ?? "?") → \(owner ?? "?")")
                return true
            }
            return false
        }
    }

    // MARK: - Views

    /// For the Analytics window (`views` from `accountViews`)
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
        Projection.accountViews(config: config, log: log, status: states.status(now: now), now: now)
    }
}
