import XCTest
@testable import Quotaback

final class AccountLoginTests: XCTestCase {
    func testBrowserLoginUsesLiteralArgumentsWithoutShell() {
        let email = "a'b;$(printf injected)@example.com"
        XCTAssertEqual(AccountLogin.arguments(for: AccountKey(provider: "claude", account: email)),
                       ["auth", "login", "--claudeai", "--email", email])
        XCTAssertEqual(AccountLogin.arguments(for: AccountKey(provider: "codex", account: email)), ["login"])
        XCTAssertNil(AccountLogin.arguments(for: AccountKey(provider: "unknown", account: email)))
    }

    func testProviderCommands() {
        XCTAssertEqual(AccountLogin.command(for: AccountKey(provider: "claude", account: "user@example.com")),
                       "claude auth login --email 'user@example.com'")
        XCTAssertEqual(AccountLogin.command(for: AccountKey(provider: "codex", account: "user@example.com")),
                       "codex login")
        XCTAssertNil(AccountLogin.command(for: AccountKey(provider: "unknown", account: "user@example.com")))
    }

    func testProviderFactsComeFromUsageProvider() {
        let claude = AccountKey(provider: "claude", account: "user@example.com")
        let codex = AccountKey(provider: "codex", account: "user@example.com")
        let unknown = AccountKey(provider: "unknown", account: "user@example.com")
        XCTAssertEqual(AccountLogin.clientName(for: claude), "Claude Code")
        XCTAssertEqual(AccountLogin.clientName(for: codex), "Codex CLI")
        XCTAssertEqual(AccountLogin.login(for: claude)?.acceptsCode, true)
        XCTAssertEqual(AccountLogin.login(for: codex)?.acceptsCode, false)
        XCTAssertEqual(AccountLogin.login(for: claude)?.executableName, "claude")
        XCTAssertEqual(AccountLogin.login(for: codex)?.executableName, "codex")
        // An unknown provider gets no login and no logo, and is not treated as Codex
        XCTAssertNil(AccountLogin.login(for: unknown))
        XCTAssertNil(AccountLogin.executable(for: unknown))
        XCTAssertNil(Providers.named("unknown"))
        XCTAssertNotNil(Providers.named("claude")?.logoPath)
        XCTAssertNotNil(Providers.named("codex")?.logoPath)
        func view(_ key: AccountKey) -> AccountView {
            AccountView(key: key, label: "", title: "", isLive: false, observedAt: nil, source: nil, error: nil, windows: [])
        }
        XCTAssertEqual(view(claude).providerName, "Claude")
        XCTAssertEqual(view(codex).providerName, "Codex")
        XCTAssertEqual(view(unknown).providerName, "Unknown")
    }

    func testShellPreservesAccountAsOneLiteralArgument() throws {
        // 設定にシェルの特殊文字があっても、展開・コマンド実行を起こさない。
        let account = "a'b;$(printf injected)`printf injected`\n@example.com"
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", "printf '%s' \(LoginCommand.quote(account))"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), account)
    }
}
