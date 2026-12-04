import Foundation

/// Decides whose observation a fetch is: the mix-up prevention for `/login`, which updates the owner info
/// (`.claude.json`) and the credentials (Keychain) separately (#13 #19 #29 #32).
/// A value with no I/O: it keeps what it has learned about credentials and returns a verdict;
/// `UsageEngine` applies the verdict to the log, the raw responses and what the panel shows.
/// Memory only — fingerprints and tokens are never stored
struct Attribution {
    /// How long a conflict must persist before it counts as a real owner change.
    /// Whichever of the owner info and the credentials `/login` writes first, both should be in place by then
    static let conflictSettle: TimeInterval = 30

    /// Credential hash → the account it was last assigned to
    private var fingerprintOwner: [String: AccountKey] = [:]
    /// Hash that conflicts with its assignment → the newly claimed owner and when it was first seen
    private var conflicts: [String: (owner: AccountKey, since: Date)] = [:]
    /// Account → hash of the credentials its latest batch came from, and when that hash was first recorded
    /// for it (to retract the whole run of a mix-up)
    private var latestFingerprint: [AccountKey: (fp: String, since: Date)] = [:]
    /// Target → a skip because the reset time is another account's: the credentials sent and the owner then.
    /// Until either changes the answer can't change, so no request is sent (#32)
    private var standingSkip: [String: (fp: String, owner: String?, other: AccountKey)] = [:]

    enum Verdict: Equatable {
        /// The owner changed during the fetch: the response may be either account's
        case ownerChanged(after: String?)
        /// Credentials not tied to anyone yet, but the weekly reset is another account's: probably still theirs.
        /// Remembered, so the next fetch isn't sent until the credentials or the owner change
        case resetMatchesOther(AccountKey)
        /// Credentials tied to another account now claim this one: wait until the pairing has settled
        case credentialsOf(AccountKey)
        /// Record it as this account's. `retract`: what was recorded for another account with these
        /// credentials since then was actually this one's
        case record(retract: Retraction?)
    }

    struct Retraction: Equatable {
        let account: AccountKey
        let from: Date
    }

    /// Before fetching: the account a standing skip points at, if it still holds (same credentials, same owner).
    /// Then no request is sent. The credentials are read only when there is a standing skip to compare with
    func skipWithoutSending(target: String, owner: String?, fingerprint: () -> String?) -> AccountKey? {
        guard let s = standingSkip[target], s.owner == owner, let fp = fingerprint(), fp == s.fp else { return nil }
        return s.other
    }

    /// After a successful fetch. `latest` is what is recorded per account (to compare weekly reset times)
    mutating func fetched(target: String, account key: AccountKey, ownerBefore before: String?, ownerAfter after: String?,
                          fingerprint: String?, windows: [WindowObservation], observedAt: Date, at now: Date,
                          latest: [AccountKey: ObservationBatch]) -> Verdict {
        // A real fetch replaces whatever a standing skip said
        standingSkip[target] = nil
        guard after == before else { return .ownerChanged(after: after) }
        guard let fp = fingerprint else { return .record(retract: nil) }

        if fingerprintOwner[fp] == nil, let other = Self.foreignCycleOwner(windows, for: key, latest: latest, now: now) {
            standingSkip[target] = (fp, before, other)   // Not tied to anyone on a skip
            return .resetMatchesOther(other)
        }
        var retraction: Retraction?
        if let prev = fingerprintOwner[fp], prev != key {
            // This may be mid-switch, so skip for now; if the pairing persists, accept the new owner
            // (independent of the order /login writes in)
            guard let c = conflicts[fp], c.owner == key, now.timeIntervalSince(c.since) >= Self.conflictSettle else {
                if conflicts[fp]?.owner != key { conflicts[fp] = (key, now) }
                return .credentialsOf(prev)
            }
            if let l = latestFingerprint[prev], l.fp == fp {
                retraction = Retraction(account: prev, from: l.since)
                latestFingerprint[prev] = nil
            }
            conflicts[fp] = nil
        }
        fingerprintOwner[fp] = key
        if latestFingerprint[key]?.fp != fp { latestFingerprint[key] = (fp, observedAt) }
        return .record(retract: retraction)
    }

    /// A real failure (not a pause): the next fetch decides afresh
    mutating func failed(target: String) {
        standingSkip[target] = nil
    }

    /// The login of `target` was switched: a standing skip no longer applies
    mutating func ownerSwitched(target: String) {
        standingSkip[target] = nil
    }

    /// Another account (same provider) whose next weekly reset the fetched windows share to the minute,
    /// while it differs from this account's own expected reset (projected over the cadence once passed).
    /// Windows this account has never observed are no evidence either way
    static func foreignCycleOwner(_ windows: [WindowObservation], for key: AccountKey,
                                  latest: [AccountKey: ObservationBatch], now: Date) -> AccountKey? {
        func expectedReset(_ account: AccountKey, _ w: WindowObservation) -> Date? {
            latest[account]?.windows.first { $0.key == w.key }.flatMap { Estimator.nextReset($0, now: now).date }
        }
        let others = latest.keys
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
}

/// What the panel shows about each fetch target besides its values: logged in, the last error,
/// a pause (429 / the gate) and a suspected mix-up (violet ring, #29). Memory only
struct TargetStates {
    /// Target → the account last observed (= currently logged in)
    private var live: [String: AccountKey] = [:]
    /// Target → the last failure (the owner at that time and the message)
    private var error: [String: (AccountKey, String)] = [:]
    /// Target → paused after a 429 (an orange dot with the last value, not an error)
    private var paused: [String: (AccountKey, Date)] = [:]
    /// Target → the owner then and the account its credentials seem to belong to
    private var mismatch: [String: (owner: AccountKey, other: AccountKey)] = [:]

    mutating func recorded(_ t: String, _ key: AccountKey) {
        live[t] = key
        error[t] = nil
        paused[t] = nil
        mismatch[t] = nil
    }

    /// Skipped because the credentials seem to be `other`'s
    mutating func suspected(_ t: String, _ key: AccountKey, credentialsOf other: AccountKey) {
        live[t] = nil
        mismatch[t] = (key, other)
    }

    mutating func ownerChanged(_ t: String) {
        live[t] = nil
        mismatch[t] = nil
    }

    /// Waiting is not an auth failure: the state is kept only while the confirmed owner is the same
    mutating func deferred(_ t: String, _ key: AccountKey, pausedUntil until: Date?) {
        if live[t] != key { live[t] = nil }
        if error[t]?.0 != key { error[t] = nil }
        if mismatch[t]?.owner != key { mismatch[t] = nil }
        if let until { pause(t, key, until) }
    }

    /// The server said 429
    mutating func rateLimited(_ t: String, _ key: AccountKey, until: Date) {
        if live[t] != key { live[t] = nil }
        if mismatch[t]?.owner != key { mismatch[t] = nil }
        pause(t, key, until)
    }

    /// Logged in but no new value
    mutating func noObservation(_ t: String, _ key: AccountKey) {
        recorded(t, key)
    }

    mutating func failed(_ t: String, _ key: AccountKey, _ message: String) {
        live[t] = nil
        mismatch[t] = nil
        error[t] = (key, message)
        paused[t] = nil
    }

    mutating func ownerSwitched(_ t: String) {
        mismatch[t] = nil
    }

    /// A pause supersedes any earlier error for the target: the last value is shown with a quiet note instead
    private mutating func pause(_ t: String, _ key: AccountKey, _ until: Date) {
        error[t] = nil
        paused[t] = (key, until)
    }

    /// Per account, for `Projection`. Pauses that have ended are left out
    func status(now: Date) -> Projection.Status {
        var status = Projection.Status(live: Set(live.values))
        for (key, msg) in error.values { status.errors[key] = msg }
        for (key, until) in paused.values where until > now { status.paused[key] = until }
        for (key, other) in mismatch.values { status.credentialsOf[key] = other }
        return status
    }
}
