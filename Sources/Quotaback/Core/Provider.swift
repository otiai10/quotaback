import Foundation

/// A usage source (provider): Claude or Codex.
/// Everything that differs per provider lives here, so adding one touches only its own files and `Providers.all`
protocol UsageProvider {
    /// The `provider` part of `AccountKey` and `config.json`
    var id: String { get }
    /// Shown in the panel header (e.g. "Claude")
    var name: String { get }
    /// SVG path data (24x24 viewBox) of the logo, or nil to show the name instead
    var logoPath: String? { get }
    /// How to log in with the provider's CLI, or nil if the app offers no login
    var login: LoginCommand? { get }
    /// Lists the targets to observe (credential locations) from the config
    func targets(config: AppConfig) -> [PollTarget]
    /// Throws if the provider's own settings in the config (`AppConfig.extras` / `AccountConfig.extras`) are malformed,
    /// so a typo mid-edit is rejected like broken JSON instead of silently changing what is observed
    func validate(config: AppConfig) throws
}

extension UsageProvider {
    func validate(config: AppConfig) throws {}
}

enum Providers {
    static let all: [UsageProvider] = [ClaudeProvider(), CodexProvider()]
    /// The provider of an account whose `provider` is omitted in config.json (configs from before Codex support)
    static let defaultID = ClaudeProvider.id

    static func targets(config: AppConfig) -> [PollTarget] {
        all.flatMap { $0.targets(config: config) }
    }

    static func validate(_ config: AppConfig) throws {
        for provider in all { try provider.validate(config: config) }
    }

    /// The provider with this id, or nil for an unknown one
    static func named(_ id: String) -> UsageProvider? {
        all.first { $0.id == id }
    }
}

/// How to log an account in with a provider's CLI
struct LoginCommand: Sendable {
    /// e.g. "Claude Code"
    let clientName: String
    /// File name looked up in PATH and the usual install directories
    let executableName: String
    /// Arguments for running the CLI directly (no shell)
    let arguments: @Sendable (_ account: String) -> [String]
    /// The command line the user can copy into a shell
    let shellCommand: @Sendable (_ account: String) -> String
    /// Whether the CLI asks for an authorization code pasted back from the browser
    let acceptsCode: Bool

    /// Quotes a value as one literal shell argument
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

/// One observation target (e.g. a Keychain entry). It is assumed to hold
/// only the account that is logged in at that moment.
struct PollTarget: @unchecked Sendable {
    let provider: String
    let id: String
    let description: String
    /// Current owner (account identifier). Must be cheap to read, without network or Keychain access
    let owner: @Sendable () -> String?
    /// Modification time of the owner source. Used to detect login switches (owner is re-read when it changes)
    let ownerStamp: @Sendable () -> Date?
    let fetch: @Sendable () async throws -> FetchedUsage
    /// Where the raw response goes once the engine knows whose it is (nil = not kept)
    var rawResponses: RawResponseStore? = nil
    /// Hash of the credentials a fetch would send now, read without a request (nil = can't tell).
    /// Lets the engine hold back a skip that can't change until the credentials do
    var credentialFingerprint: (@Sendable () -> String?)? = nil
}

/// Keeps raw responses for debugging under the account they were recorded for.
/// The provider owns the file names; the engine decides the account
protocol RawResponseStore: Sendable {
    /// The response was recorded as `account`'s
    func confirm(_ data: Data, account: String)
    /// What was recorded as `account`'s turned out to be another account's
    func discard(account: String)
}

struct FetchedUsage {
    var windows: [WindowObservation]
    /// Hash of the credentials used (kept in memory only, never stored)
    var credentialFingerprint: String? = nil
    /// When the values are from. nil if just fetched from the API (= fetch time).
    /// For past values read from logs etc., the time they were recorded
    var asOf: Date? = nil
    /// The response as received, handed to `PollTarget.rawResponses` only after it is recorded
    var raw: Data? = nil
}
