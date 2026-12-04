import Foundation

/// An account to show. Which credentials belong to whom is decided at runtime (for Claude, the email in `.claude.json`).
struct AccountConfig: Codable, Identifiable, Hashable {
    var email: String              // Account identifier (an email address for both Claude and Codex)
    /// Short mark shown in the menu bar (e.g. "🏈"). Prefixes the header in the panel
    var emoji: String?
    /// Display name (e.g. "Personal"). Shown in the panel instead of the email; also in the menu bar if there is no emoji
    var label: String?
    /// `Providers.defaultID` when omitted (older configs). Always written out
    var provider: String
    /// Keys this type doesn't know, kept as written. A provider may read its own (e.g. Claude's legacy credential fields)
    var extras: [String: JSONValue] = [:]

    init(email: String, emoji: String? = nil, label: String? = nil, provider: String = Providers.defaultID,
         extras: [String: JSONValue] = [:]) {
        self.email = email
        self.emoji = emoji
        self.label = label
        self.provider = provider
        self.extras = extras
    }

    var key: AccountKey { AccountKey(provider: provider, account: email) }
    var id: String { key.id }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case email, emoji, label, provider
        case name   // Legacy key for email: read, never written
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let email = try c.decodeIfPresent(String.self, forKey: .email) {
            self.email = email
        } else {
            self.email = try c.decode(String.self, forKey: .name)
        }
        // An empty string means unset
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji).flatMap { $0.isEmpty ? nil : $0 }
        label = try c.decodeIfPresent(String.self, forKey: .label).flatMap { $0.isEmpty ? nil : $0 }
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? Providers.defaultID
        extras = try decoder.container(keyedBy: AnyCodingKey.self)
            .unknownKeys(excluding: Set(CodingKeys.allCases.map(\.rawValue)))
    }

    func encode(to encoder: Encoder) throws {
        var unknown = encoder.container(keyedBy: AnyCodingKey.self)
        for (key, value) in extras { try unknown.encode(value, forKey: AnyCodingKey(key)) }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(email, forKey: .email)
        try c.encodeIfPresent(emoji, forKey: .emoji)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encode(provider, forKey: .provider)
    }
}

struct AppConfig: Codable, Equatable {
    /// Display language, "en" or "ja". Defaults to English
    var language: String?
    var accounts: [AccountConfig]
    /// Keys this type doesn't know, kept as written. Providers read their own settings from here
    /// (e.g. Claude's `sources`); a leftover `refreshSeconds` also stays untouched
    var extras: [String: JSONValue] = [:]

    init(language: String? = nil, accounts: [AccountConfig], extras: [String: JSONValue] = [:]) {
        self.language = language
        self.accounts = accounts
        self.extras = extras
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case language, accounts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        accounts = try c.decode([AccountConfig].self, forKey: .accounts)
        extras = try decoder.container(keyedBy: AnyCodingKey.self)
            .unknownKeys(excluding: Set(CodingKeys.allCases.map(\.rawValue)))
    }

    func encode(to encoder: Encoder) throws {
        var unknown = encoder.container(keyedBy: AnyCodingKey.self)
        for (key, value) in extras { try unknown.encode(value, forKey: AnyCodingKey(key)) }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encode(accounts, forKey: .accounts)
    }

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quotaback", isDirectory: true)
    static let path = directory.appendingPathComponent("config.json")

    static let fallback = AppConfig(
        // Observed accounts are appended automatically
        accounts: []
    )

    /// Reads the config file. If it doesn't exist, writes the default and returns it.
    static func load(from url: URL = path) -> AppConfig {
        if case .success(let cfg) = read(from: url) { return cfg }
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? enc.encode(fallback) { try? data.write(to: url) }
        }
        return fallback
    }

    /// Reads the config file. Fails if it is missing or broken (so a typo mid-edit doesn't wipe the settings)
    static func read(from url: URL = path) -> Result<AppConfig, Error> {
        Result {
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(AppConfig.self, from: data)
            try Providers.validate(config)
            return config
        }
    }

    /// Whether a change needs a refetch: the accounts or any provider setting (the keys this type doesn't know) changed.
    /// Not for display-only changes (language, emoji, label). Editing a key no provider reads (e.g. a leftover
    /// `refreshSeconds`; the fetch interval isn't configurable, see `PollSchedule`) also refetches, which is harmless
    func needsRefetch(comparedTo other: AppConfig) -> Bool {
        extras != other.extras
            || accounts.map(\.key) != other.accounts.map(\.key)
            || accounts.map(\.extras) != other.accounts.map(\.extras)
    }

    /// This config with observed accounts that are missing from it appended. nil if nothing to add.
    /// emoji and label are left out (the panel shows the email). Unknown owners (starting with "?") are skipped
    func addingAccounts(_ keys: [AccountKey]) -> AppConfig? {
        let existing = Set(accounts.map(\.key))
        let missing = Set(keys).subtracting(existing)
            .filter { !$0.account.isEmpty && !$0.account.hasPrefix("?") }
            .sorted()
        guard !missing.isEmpty else { return nil }
        var new = self
        new.accounts += missing.map { key in
            AccountConfig(email: key.account, provider: key.provider)
        }
        return new
    }

    /// Appends observed accounts to config.json. Returns the new config if anything was added.
    /// Re-reads the file right before and appends to it (keeping user edits). Leaves it alone if it can't be read
    static func registerAccounts(_ keys: [AccountKey], at url: URL = path) -> AppConfig? {
        guard case .success(let current) = read(from: url),
              let new = current.addingAccounts(keys) else { return nil }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(new), (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return new
    }

    static func modificationDate(of url: URL = path) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
