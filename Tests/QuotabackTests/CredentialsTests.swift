import XCTest
@testable import Quotaback

final class CredentialsTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotaback-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    func testEmailFromProfile() {
        let json = #"{"numStartups": 3, "oauthAccount": {"emailAddress": "Work.User@Example.COM", "organizationName": "x"}}"#
        XCTAssertEqual(CredentialSource.email(fromProfile: Data(json.utf8)), "work.user@example.com")
        XCTAssertNil(CredentialSource.email(fromProfile: Data(#"{"numStartups": 3}"#.utf8)))
        XCTAssertNil(CredentialSource.email(fromProfile: Data("not json".utf8)))
    }

    func testProfilePathResolution() {
        let home = NSHomeDirectory()
        XCTAssertEqual(CredentialSource.defaultKeychain.resolvedProfilePath, home + "/.claude.json")
        XCTAssertEqual(CredentialSource(credentialsPath: "~/.claude-work/.credentials.json").resolvedProfilePath,
                       home + "/.claude-work/.claude.json")
        XCTAssertEqual(CredentialSource(credentialsPath: "~/.claude/.credentials.json").resolvedProfilePath,
                       home + "/.claude.json")
        XCTAssertNil(CredentialSource(keychainService: "Claude Code-credentials-abcd1234").resolvedProfilePath)
        XCTAssertEqual(CredentialSource(keychainService: "x", profilePath: "~/p.json").resolvedProfilePath,
                       home + "/p.json")
    }

    func testOwnerEmailReadsProfileNextToCredentials() throws {
        let dir = tmp.appendingPathComponent(".claude-work")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount": {"emailAddress": "w@example.com"}}"#.utf8)
            .write(to: dir.appendingPathComponent(".claude.json"))
        let source = CredentialSource(credentialsPath: dir.appendingPathComponent(".credentials.json").path)
        XCTAssertEqual(source.ownerEmail(), "w@example.com")
        XCTAssertEqual(CredentialSource(keychainService: "x", email: "Manual@Example.com").ownerEmail(),
                       "manual@example.com")
    }

    func testDiscoverFindsCredentialFiles() throws {
        let fm = FileManager.default
        for name in [".claude-work", ".claude", ".claude-empty", ".other"] {
            try fm.createDirectory(at: tmp.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in [".claude-work", ".claude", ".other"] {
            try Data("{}".utf8).write(to: tmp.appendingPathComponent("\(name)/.credentials.json"))
        }
        let envDir = tmp.appendingPathComponent("custom")
        try fm.createDirectory(at: envDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: envDir.appendingPathComponent(".credentials.json"))

        let found = CredentialSource.discover(environment: ["CLAUDE_CONFIG_DIR": envDir.path], home: tmp)

        XCTAssertEqual(found.first, .defaultKeychain)
        XCTAssertEqual(found.dropFirst().compactMap(\.credentialsPath).map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent
        }, ["custom", ".claude", ".claude-work"])
    }

    func testLegacyConfigMigratesToSources() throws {
        // Legacy format (keychainService written directly in accounts)
        let json = """
        {"refreshSeconds": 300, "accounts": [
          {"label": "P", "name": "personal@example.com", "keychainService": "Claude Code-credentials"},
          {"label": "W", "name": "work@example.com", "keychainService": "Claude Code-credentials-<SUFFIX>"}
        ]}
        """
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        let extra = CredentialSource(credentialsPath: "/tmp/x/.credentials.json")
        let sources = cfg.effectiveSources(discovered: [.defaultKeychain, extra])

        XCTAssertEqual(sources, [.defaultKeychain, extra], "placeholders are dropped, duplicates merged")
        XCTAssertEqual(cfg.accounts.map(\.id), ["claude:personal@example.com", "claude:work@example.com"])

        var explicit = cfg
        explicit.extras["sources"] = try sourcesJSON([extra])
        XCTAssertEqual(explicit.effectiveSources(discovered: [.defaultKeychain]), [extra], "no discovery when sources is set")
    }

    func testFingerprintIsStableAndShort() {
        XCTAssertEqual(CredentialSource.fingerprint("abc"), CredentialSource.fingerprint("abc"))
        XCTAssertNotEqual(CredentialSource.fingerprint("abc"), CredentialSource.fingerprint("abd"))
        XCTAssertEqual(CredentialSource.fingerprint("abc").count, 16)
    }
}

final class AppConfigTests: XCTestCase {
    let base = AppConfig(accounts: [
        AccountConfig(email: "p@example.com", label: "P"),
        AccountConfig(email: "w@example.com", label: "W"),
    ])

    func testLabelOnlyChangeDoesNotNeedRefetch() {
        var new = base
        new.accounts[0].label = "🏠"
        new.accounts[1].label = "💼"
        XCTAssertNotEqual(new, base)
        XCTAssertFalse(new.needsRefetch(comparedTo: base))
    }

    func testSourceOrAccountChangeNeedsRefetch() throws {
        var sources = base
        sources.extras["sources"] = try sourcesJSON([CredentialSource(credentialsPath: "~/.claude-work/.credentials.json")])
        XCTAssertTrue(sources.needsRefetch(comparedTo: base))

        var account = base
        account.accounts.append(AccountConfig(email: "x@example.com", label: "X"))
        XCTAssertTrue(account.needsRefetch(comparedTo: base))

        var legacy = base
        legacy.accounts[0].extras["keychainService"] = .string("Claude Code-credentials")
        XCTAssertTrue(legacy.needsRefetch(comparedTo: base))

        var display = base
        display.language = "ja"
        display.accounts[0].emoji = "🏈"
        XCTAssertFalse(display.needsRefetch(comparedTo: base))
    }

    func testAddingAccountsAppendsOnlyMissingKnownOwners() throws {
        let new = try XCTUnwrap(base.addingAccounts([
            AccountKey(provider: "claude", account: "P@example.com"),   // Already present (case-insensitive)
            AccountKey(provider: "codex", account: "p@example.com"),    // Same email, different provider: separate
            AccountKey(provider: "claude", account: "?Keychain"),       // Unknown owners are not added
        ]))
        XCTAssertEqual(new.accounts.count, 3)
        XCTAssertEqual(new.accounts[2].key, AccountKey(provider: "codex", account: "p@example.com"))
        XCTAssertNil(new.accounts[2].label, "no label is written (the panel shows the email)")
        XCTAssertNil(new.accounts[2].emoji)
        XCTAssertEqual(new.accounts[2].provider, "codex")
        XCTAssertNil(base.addingAccounts([AccountKey(provider: "claude", account: "w@example.com")]))
    }

    func testRegisterAccountsKeepsUserEditsAndSkipsBrokenFile() throws {
        let url = try tempDirectory().appendingPathComponent("config.json")
        var edited = base
        edited.accounts[0].label = "🏈"
        try JSONEncoder().encode(edited).write(to: url)

        let codex = AccountKey(provider: "codex", account: "p@example.com")
        let new = try XCTUnwrap(AppConfig.registerAccounts([codex], at: url))
        XCTAssertEqual(new.accounts.first?.label, "🏈")
        let reread = try AppConfig.read(from: url).get()
        XCTAssertEqual(reread, new)
        XCTAssertEqual(reread.accounts[0].provider, "claude")
        XCTAssertNil(AppConfig.registerAccounts([codex], at: url))   // Second time is a no-op

        let broken = #"{"refreshSeconds": 300, "accounts": ["#
        try Data(broken.utf8).write(to: url)
        XCTAssertNil(AppConfig.registerAccounts([codex], at: url))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), broken)
    }

    func testAccountReadsLegacyNameAndWritesEmail() throws {
        let json = #"{"refreshSeconds": 300, "accounts": [{"label": "P", "name": "p@example.com"}, {"email": "w@example.com", "emoji": "", "label": ""}]}"#
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.accounts.map(\.email), ["p@example.com", "w@example.com"])
        XCTAssertEqual(cfg.accounts[0].label, "P")
        XCTAssertNil(cfg.accounts[1].label, "an empty label means unset")
        XCTAssertNil(cfg.accounts[1].emoji)

        let written = try XCTUnwrap(String(data: JSONEncoder().encode(cfg), encoding: .utf8))
        XCTAssertTrue(written.contains(#""email":"p@example.com""#))
        XCTAssertFalse(written.contains(#""name""#), "the legacy key is not written")
        XCTAssertFalse(written.contains(#""label":"""#))
        XCTAssertFalse(written.contains(#""emoji""#))
    }

    func testProviderIsExplicitWhenSavingLegacyAndDiscoveredAccounts() throws {
        let json = #"{"refreshSeconds":300,"accounts":[{"email":"p@example.com"},{"email":"w@example.com","provider":null}]}"#
        let legacy = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(legacy.accounts.map(\.provider), ["claude", "claude"])
        let updated = try XCTUnwrap(legacy.addingAccounts([
            AccountKey(provider: "claude", account: "new@example.com"),
            AccountKey(provider: "codex", account: "p@example.com"),
        ]))
        let data = try JSONEncoder().encode(updated)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let accounts = try XCTUnwrap(object["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.compactMap { $0["provider"] as? String },
                       ["claude", "claude", "claude", "codex"])
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: data), updated)
    }

    /// A v0.1.0-style config reads the same accounts and Claude locations, and a rewrite keeps every key (#46)
    func testV010ConfigReadsTheSameAndSurvivesRewrite() throws {
        let url = try tempDirectory().appendingPathComponent("config.json")
        let json = """
        {"refreshSeconds": 300, "language": "ja", "accounts": [
          {"label": "P", "name": "p@example.com", "keychainService": "Claude Code-credentials"},
          {"emoji": "💼", "email": "w@example.com", "credentialsPath": "~/.claude-work/.credentials.json", "note": 1}
        ]}
        """
        try Data(json.utf8).write(to: url)
        guard case .success(let cfg) = AppConfig.read(from: url) else { return XCTFail() }
        XCTAssertEqual(cfg.accounts.map(\.id), ["claude:p@example.com", "claude:w@example.com"])
        XCTAssertEqual(cfg.effectiveSources(discovered: []),
                       [CredentialSource(keychainService: "Claude Code-credentials"),
                        CredentialSource(credentialsPath: "~/.claude-work/.credentials.json")])

        let new = try XCTUnwrap(AppConfig.registerAccounts([AccountKey(provider: "codex", account: "c@example.com")], at: url))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(object["refreshSeconds"] as? Int, 300, "unknown keys are kept")
        let accounts = try XCTUnwrap(object["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts[0]["email"] as? String, "p@example.com")
        XCTAssertNil(accounts[0]["name"], "the legacy key is written as email")
        XCTAssertEqual(accounts[0]["keychainService"] as? String, "Claude Code-credentials")
        XCTAssertEqual(accounts[1]["credentialsPath"] as? String, "~/.claude-work/.credentials.json")
        XCTAssertEqual(accounts[1]["note"] as? Int, 1)
        XCTAssertEqual(accounts.compactMap { $0["provider"] as? String }, ["claude", "claude", "codex"])
        guard case .success(let reread) = AppConfig.read(from: url) else { return XCTFail() }
        XCTAssertEqual(reread, new)
        XCTAssertEqual(reread.effectiveSources(discovered: []), cfg.effectiveSources(discovered: []))
    }

    /// `sources` wins over legacy fields and discovery, and survives a rewrite (#46)
    func testSourcesAreKeptAndTakePriority() throws {
        let url = try tempDirectory().appendingPathComponent("config.json")
        let json = """
        {"sources": [{"credentialsPath": "~/.claude-work/.credentials.json", "email": "w@example.com"}],
         "accounts": [{"email": "p@example.com", "keychainService": "Claude Code-credentials"}]}
        """
        try Data(json.utf8).write(to: url)
        guard case .success(let cfg) = AppConfig.read(from: url) else { return XCTFail() }
        let expected = [CredentialSource(credentialsPath: "~/.claude-work/.credentials.json", email: "w@example.com")]
        XCTAssertEqual(cfg.effectiveSources(discovered: [.defaultKeychain]), expected)

        _ = try XCTUnwrap(AppConfig.registerAccounts([AccountKey(provider: "claude", account: "w@example.com")], at: url))
        guard case .success(let reread) = AppConfig.read(from: url) else { return XCTFail() }
        XCTAssertEqual(reread.effectiveSources(discovered: [.defaultKeychain]), expected)
    }

    /// A malformed Claude setting is rejected like broken JSON, so the previous config stays in use (#46)
    func testReadFailsOnMalformedClaudeSettings() throws {
        let url = try tempDirectory().appendingPathComponent("config.json")
        try Data(#"{"sources": "oops", "accounts": []}"#.utf8).write(to: url)
        guard case .failure = AppConfig.read(from: url) else { return XCTFail("malformed sources must fail") }
        try Data(#"{"accounts": [{"email": "p@example.com", "keychainService": 1}]}"#.utf8).write(to: url)
        guard case .failure = AppConfig.read(from: url) else { return XCTFail("malformed legacy field must fail") }
    }

    func testReadFailsOnBrokenJSONInsteadOfFallingBack() throws {
        let url = try tempDirectory().appendingPathComponent("config.json")
        try Data(#"{"refreshSeconds": 300, "accounts": [{"label": "🏠", "name": "p@example.com"#.utf8).write(to: url)
        guard case .failure = AppConfig.read(from: url) else { return XCTFail("broken JSON must fail") }

        try Data(#"{"refreshSeconds": 300, "accounts": [{"label": "🏠", "name": "p@example.com"}]}"#.utf8).write(to: url)
        guard case .success(let cfg) = AppConfig.read(from: url) else { return XCTFail() }
        XCTAssertEqual(cfg.accounts.first?.label, "🏠")
    }
}

/// `sources` as it would appear in config.json
func sourcesJSON(_ sources: [CredentialSource]) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(sources))
}
