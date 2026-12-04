import Foundation

/// What the panel, the menu bar and the Analytics window show, worked out from the stored observations,
/// the current time and what the engine knows about each account right now.
/// Pure functions: nothing here fetches, records or keeps state (#48, #50)
enum Projection {
    /// What the engine knows about the accounts at this moment (not stored)
    struct Status {
        /// Accounts whose credentials are in use now (logged in)
        var live: Set<AccountKey> = []
        /// Account → the last real error (not a pause)
        var errors: [AccountKey: String] = [:]
        /// Account → until when fetching is paused (429 / the gate). The caller leaves out pauses that have ended
        var paused: [AccountKey: Date] = [:]
        /// Account → the account its credentials seem to belong to, while fetches are skipped as a mix-up (#29)
        var credentialsOf: [AccountKey: AccountKey] = [:]
    }

    /// How long after an observation a logged-in account's value still counts as current (exact)
    static let freshness: TimeInterval = PollSchedule.regular + PollSchedule.slack

    /// Configured accounts (in order), then accounts found through observations, errors or pauses (sorted)
    static func accountViews(config: [AccountConfig], log: ObservationLog, status: Status, now: Date) -> [AccountView] {
        var keys = config.map(\.key)
        keys += Set(log.latest.keys).union(status.errors.keys).union(status.paused.keys).subtracting(keys).sorted()

        // Without a label, the panel header is the part before @, or the full address if it collides with another email
        let localParts = Dictionary(grouping: Set(keys.map(\.account)), by: localPart)

        func title(_ key: AccountKey) -> String {
            let cfg = config.first { $0.key == key }
            let local = localPart(key.account)
            let name = (localParts[local]?.count ?? 0) > 1 ? key.account : local
            return [cfg?.emoji, cfg?.label ?? name].compactMap { $0 }.joined(separator: " ")
        }

        return keys.map { key in
            let cfg = config.first { $0.key == key }
            let batch = log.latest[key]
            let isLive = status.live.contains(key)
            // Even when logged in, an old value (e.g. a past record read from logs) excludes later usage, so it is a lower bound
            let isFresh = isLive && batch.map { now.timeIntervalSince($0.observedAt) <= freshness } ?? false
            let windows = (batch?.windows ?? []).map { w in
                Estimator.estimate(w, observedAt: batch!.observedAt, isLive: isFresh,
                                   history: log.points(account: key, window: w), now: now)
            }
            return AccountView(key: key,
                               label: cfg?.emoji ?? cfg?.label ?? defaultLabel(for: key),
                               title: title(key),
                               isLive: isLive,
                               observedAt: batch?.observedAt,
                               source: batch?.source,
                               error: status.errors[key],
                               windows: windows,
                               pausedUntil: status.paused[key],
                               credentialsOf: status.credentialsOf[key].map(title))
        }
    }

    /// For the Analytics window: cycle summaries and the current cycle of every shown account (`views` from `accountViews`)
    static func analytics(views: [AccountView], log: ObservationLog, now: Date) -> AnalyticsInput {
        AnalyticsInput(
            cycles: log.cycles,
            titles: Dictionary(views.map { ($0.key, $0.title) }, uniquingKeysWith: { a, _ in a }),
            // Accounts not logged in too: their lines stop at the last observation (faded, no projection)
            live: views.flatMap { v in
                v.windows.map { AnalyticsInput.LiveWindow(account: v.key, estimate: $0,
                                                          points: log.points(account: v.key, window: $0.window),
                                                          isLive: v.isLive) }
            },
            now: now)
    }

    /// Menu bar text when there is neither emoji nor label: the first letter of the email, or "?" if the owner is unknown
    private static func defaultLabel(for key: AccountKey) -> String {
        guard !key.account.hasPrefix("?"), let c = key.account.first else { return "?" }
        return String(c).uppercased()
    }

    /// The part of the email before @ (the whole string if there is no @)
    static func localPart(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@"), at != email.startIndex else { return email }
        return String(email[..<at])
    }
}
