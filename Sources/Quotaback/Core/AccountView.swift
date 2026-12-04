import Foundation

/// One account as the panel and the menu bar show it. Built by `Projection`
struct AccountView: Identifiable, Hashable {
    let key: AccountKey
    let label: String   // For the menu bar
    let title: String   // Panel header: emoji + label (or the part of the email before @ without a label)
    let isLive: Bool
    let observedAt: Date?
    let source: String?
    let error: String?
    let windows: [WindowEstimate]
    /// Set while the gate is holding back after a 429: the windows above are the last value, the login dot turns orange
    var pausedUntil: Date? = nil
    /// Set while fetching is skipped because the credentials seem to be this other account's (its panel title).
    /// The login mark shows a violet ring; the reason and the fix are in the tooltip (#29)
    var credentialsOf: String? = nil

    var id: String { key.id }

    var providerName: String {
        Providers.named(key.provider)?.name ?? key.provider.capitalized
    }

    /// Representative window: the fullest usage-limit window (the menu bar % is this window's value).
    /// On a tie, the one resetting later (the slower one to recover is the binding constraint)
    var representative: WindowEstimate? {
        windows.filter(\.window.isLimit).max { a, b in
            if a.lowerBound != b.lowerBound { return a.lowerBound < b.lowerBound }
            return (a.window.resetsAt ?? .distantPast) < (b.window.resetsAt ?? .distantPast)
        }
    }

    /// For the menu bar: the maximum lower bound among usage-limit windows
    var peak: Double? { representative?.lowerBound }

    var menuBarText: String {
        if let p = peak {
            let v = "\(Int(p.rounded()))%"
            if case .exact = representative?.value { return "\(label) \(v)" }
            return "\(label) ≥\(v)"
        }
        return error != nil ? "\(label) !" : "\(label) –"
    }
}
