import Foundation

/// OpenAI Codex CLI usage limits (the 5h limit / Weekly limit in `/status`).
///
/// Unlike Claude, no API calls. On every response Codex writes `rate_limits` to its session log
/// (`$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl`) as a `token_count` event,
/// so the latest record is read as an observation at that time. No tokens are used.
struct CodexProvider: UsageProvider {
    static let id = "codex"
    var id: String { Self.id }
    let name = "Codex"
    /// Simple Icons 13.21.0 (CC0-1.0); the mark itself belongs to OpenAI
    let logoPath: String? = "M22.2819 9.8211a5.9847 5.9847 0 0 0-.5157-4.9108 6.0462 6.0462 0 0 0-6.5098-2.9A6.0651 6.0651 0 0 0 4.9807 4.1818a5.9847 5.9847 0 0 0-3.9977 2.9 6.0462 6.0462 0 0 0 .7427 7.0966 5.98 5.98 0 0 0 .511 4.9107 6.051 6.051 0 0 0 6.5146 2.9001A5.9847 5.9847 0 0 0 13.2599 24a6.0557 6.0557 0 0 0 5.7718-4.2058 5.9894 5.9894 0 0 0 3.9977-2.9001 6.0557 6.0557 0 0 0-.7475-7.0729zm-9.022 12.6081a4.4755 4.4755 0 0 1-2.8764-1.0408l.1419-.0804 4.7783-2.7582a.7948.7948 0 0 0 .3927-.6813v-6.7369l2.02 1.1686a.071.071 0 0 1 .038.052v5.5826a4.504 4.504 0 0 1-4.4945 4.4944zm-9.6607-4.1254a4.4708 4.4708 0 0 1-.5346-3.0137l.142.0852 4.783 2.7582a.7712.7712 0 0 0 .7806 0l5.8428-3.3685v2.3324a.0804.0804 0 0 1-.0332.0615L9.74 19.9502a4.4992 4.4992 0 0 1-6.1408-1.6464zM2.3408 7.8956a4.485 4.485 0 0 1 2.3655-1.9728V11.6a.7664.7664 0 0 0 .3879.6765l5.8144 3.3543-2.0201 1.1685a.0757.0757 0 0 1-.071 0l-4.8303-2.7865A4.504 4.504 0 0 1 2.3408 7.872zm16.5963 3.8558L13.1038 8.364 15.1192 7.2a.0757.0757 0 0 1 .071 0l4.8303 2.7913a4.4944 4.4944 0 0 1-.6765 8.1042v-5.6772a.79.79 0 0 0-.407-.667zm2.0107-3.0231l-.142-.0852-4.7735-2.7818a.7759.7759 0 0 0-.7854 0L9.409 9.2297V6.8974a.0662.0662 0 0 1 .0284-.0615l4.8303-2.7866a4.4992 4.4992 0 0 1 6.6802 4.66zM8.3065 12.863l-2.02-1.1638a.0804.0804 0 0 1-.038-.0567V6.0742a4.4992 4.4992 0 0 1 7.3757-3.4537l-.142.0805L8.704 5.459a.7948.7948 0 0 0-.3927.6813zm1.0976-2.3654l2.602-1.4998 2.6069 1.4998v2.9994l-2.5974 1.4997-2.6067-1.4997Z"
    let login: LoginCommand? = LoginCommand(
        clientName: "Codex CLI",
        executableName: "codex",
        arguments: { _ in ["login"] },
        shellCommand: { _ in "codex login" },
        acceptsCode: false)

    func targets(config: AppConfig) -> [PollTarget] {
        CodexHome.discover().map { home in
            PollTarget(
                provider: Self.id,
                id: "codex:\(home.url.path)",
                description: "Codex \(home.displayPath)",
                owner: { home.ownerEmail() },
                ownerStamp: { home.authStamp() },
                fetch: { try home.fetch() })
        }
    }
}

/// One Codex home directory (`~/.codex` by default, overridable with `$CODEX_HOME`)
struct CodexHome: Sendable {
    let url: URL

    var displayPath: String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    var authURL: URL { url.appendingPathComponent("auth.json") }
    var sessionsURL: URL { url.appendingPathComponent("sessions") }

    static func discover(environment: [String: String] = ProcessInfo.processInfo.environment,
                         home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [CodexHome] {
        var dirs: [URL] = []
        if let dir = environment["CODEX_HOME"], !dir.isEmpty {
            dirs.append(URL(fileURLWithPath: (dir as NSString).expandingTildeInPath))
        }
        dirs.append(home.appendingPathComponent(".codex"))
        var seen = Set<String>()
        return dirs
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("auth.json").path) }
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
            .map { CodexHome(url: $0) }
    }

    // MARK: - Owner

    /// The `email` claim of `tokens.id_token` (a JWT) in `auth.json`. The signature isn't verified (only used to tell accounts apart)
    func ownerEmail() -> String? {
        guard let data = FileManager.default.contents(atPath: authURL.path) else { return nil }
        return Self.email(fromAuth: data)
    }

    static func email(fromAuth data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let idToken = tokens["id_token"] as? String else { return nil }
        let parts = idToken.split(separator: ".")
        guard parts.count >= 2, let payload = base64URLDecode(String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let email = claims["email"] as? String, !email.isEmpty else { return nil }
        return email.lowercased()
    }

    static func base64URLDecode(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }

    func authStamp() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: authURL.path))?[.modificationDate] as? Date
    }

    // MARK: - Fetch

    func fetch() throws -> FetchedUsage {
        guard let event = CodexRolloutReader.latestRateLimits(sessions: sessionsURL) else {
            throw UsageError.noObservation(L10n.codexNoRecord)
        }
        // Logs don't say whose session they are. Records older than last_refresh in auth.json,
        // which is written on every login (and token refresh), may not be the current owner's, so skip them
        if let since = lastRefresh() ?? authStamp(), event.at < since {
            throw UsageError.noObservation(L10n.codexNoRecordSinceLogin)
        }
        return FetchedUsage(windows: event.windows, asOf: event.at)
    }

    private func lastRefresh() -> Date? {
        guard let data = FileManager.default.contents(atPath: authURL.path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let s = json["last_refresh"] as? String else { return nil }
        return CodexRolloutReader.parseTimestamp(s)
    }
}
