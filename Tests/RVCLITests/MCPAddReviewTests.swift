import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVMCP
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

private typealias JSONValue = RVMCP.JSONValue

/// `rv mcp add` / `rv mcp remove` against odd and changing host configs, in
/// temporary HOMEs. Kept from the adoption review, where each was a probe.
@Suite("rv mcp add: review regressions")
struct MCPAddReviewTests {
    typealias Fixture = MCPCommandTests.Fixture
    static let token = "ghp_abcdefghijklmnopqrstuvwxyz0123456789"

    static func cursor(token: String = token, command: String = "npx") -> String {
        """
        {
          "mcpServers": {
            "github": {
              "command": "\(command)",
              "args": ["-y", "@modelcontextprotocol/server-github"],
              "env": {"GITHUB_PERSONAL_ACCESS_TOKEN": "\(token)"}
            }
          }
        }

        """
    }

    final class Presence: Sendable {
        let reasons = Mutex<[String]>([])
        let during: @Sendable () -> Void
        init(during: @escaping @Sendable () -> Void = {}) { self.during = during }
        var presence: UserPresence {
            UserPresence { reason, _ in
                self.reasons.withLock { $0.append(reason) }
                self.during()
                return .confirmed(method: "test")
            }
        }
    }

    static func request(
        _ fixture: Fixture, hosts: Set<MCPHost>?, typed: String?, project: URL? = nil, preview: Bool = false,
        details: Bool = false
    ) throws -> MCPAdoptRun.Request {
        let rv = try MCPAddTests.rv(fixture)
        return MCPAdoptRun.Request(
            hosts: hosts, typed: typed, project: project, preview: preview, details: details, rvPath: rv, rvExecutable: rv)
    }

    static func run(
        _ fixture: Fixture, _ request: MCPAdoptRun.Request, presence: Presence = Presence()
    ) async -> (Result<String, CommandFailure>, String) {
        let shown = Mutex("")
        let result = await MCPAdoptRun.add(
            request, environment: fixture.environment(presence: presence.presence),
            show: { piece in shown.withLock { $0 += piece } })
        return (result, shown.withLock { $0 })
    }

    static func text(_ result: Result<String, CommandFailure>) -> String {
        switch result {
        case .success(let text): "SUCCESS\n" + text
        case .failure(let failure): "FAILURE\n" + failure.message
        }
    }

    // MARK: B1: an agent-runnable preview never leaks

    @Test func previewOfArgsThatAreNotAllTextLeavesTheServerAndLeaksNothing() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", #"{"mcpServers": {"srv": {"command": "srv-mcp", "args": ["--token", "hunter2pw", 1]}}}"#)
        let (result, _) = await Self.run(
            fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor", preview: true, details: true))
        let text = Self.text(result)
        #expect(text.contains("hunter2pw") == false)
        #expect(text.contains("✕ srv  \(MCPInventory.argsNotText)"))
    }

    /// The survey row (not only the diff), `rv mcp list` and `check`
    /// never show a flag value from a one-string command line or free text.
    @Test(arguments: [
        #"{"mcpServers": {"srv": {"command": "srv-mcp --api-key hunter2pw"}}}"#,
        #"{"mcpServers": {"srv": {"command": "srv-mcp --token=hunter2pw"}}}"#,
        #"{"mcpServers": {"srv": {"command": "srv-mcp", "args": ["--api-key", "hunter2pw"]}}}"#,
        #"{"mcpServers": {"srv": {"command": "srv-mcp", "cwd": "/w/token=hunter2pw", "description": "my token is hunter2pw"}}}"#,
        #"{"mcpServers": {"srv": {"command": "srv-mcp --api-key", "args": ["hunter2pw"]}}}"#,
        #"{"mcpServers": {"srv": {"command": "API_KEY=hunter2pw srv-mcp"}}}"#,
        #"{"mcpServers": {"srv": {"command": "srv-mcp", "args": ["--api-key hunter2pw"]}}}"#,
    ])
    func rowsAndListNeverShowTheSecret(_ json: String) async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", json)
        let (result, _) = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor", preview: true))
        let text = Self.text(result)
        #expect(text.contains("hunter2pw") == false, "add --preview: \(text)")
        let environment = fixture.environment()
        let report = MCPRun.report(
            environment, project: nil, configuration: try MCPRun.configuration(environment).get(), rvExecutable: "")
        for shown in [MCPRun.listText(report, home: fixture.home), MCPReview.checkText(report, home: fixture.home)] {
            #expect(shown.contains("hunter2pw") == false, "list/check: \(shown)")
        }
    }

    /// The import would copy a one-string command's credential into
    /// mcp.json, where ps shows it: rv leaves it, with the args' reason.
    @Test func aCredentialInAOneStringCommandIsLeftWithTheArgsReason() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", #"{"mcpServers": {"srv": {"command": "srv-mcp --api-key hunter2pw"}}}"#)
        let (result, _) = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor", details: true))
        let text = Self.text(result)
        #expect(text.contains("✕ srv  a credential is in its args, where ps shows it to every user; pass it as an environment variable instead"))
        #expect(FileManager.default.fileExists(atPath: MCPAddTests.mcpJSON(fixture).path) == false)
    }

    /// The host file changes after the post-confirmation check passed (here,
    /// while a key is stored): no host is rewritten, and the person learns
    /// what the import already put in mcp.json and the keychain.
    @Test func aChangeAfterTheImportLandedSaysWhatIsAlreadyIn() async throws {
        let fixture = Fixture()
        let cursorURL = try fixture.write(".cursor/mcp.json", Self.cursor())
        let later = Self.cursor(command: "/opt/later/github-mcp")
        let items = Mutex<[String: Data]>([:])
        let writer = SecretKeychainWriter(
            store: { service, account, value in
                items.withLock { $0["\(service)/\(account)"] = value }
                try? Data(later.utf8).write(to: cursorURL)
                return true
            },
            delete: { service, account in
                _ = items.withLock { $0.removeValue(forKey: "\(service)/\(account)") }
                return true
            })
        let result = await MCPAdoptRun.add(
            try Self.request(fixture, hosts: [.cursor], typed: "cursor"),
            environment: fixture.environment(keychain: writer), show: { _ in })
        guard case .failure(let failure) = result else {
            Issue.record("add rewrote a file that changed after the owner confirmed it")
            return
        }
        #expect(failure.message == """
            ✕ ~/.cursor/mcp.json changed since you confirmed; no host was rewritten
              already in mcp.json: github
              already in \(SecretKeychain.storeName): GITHUB_PERSONAL_ACCESS_TOKEN
            > rv mcp add cursor
            """)
        #expect(fixture.text(".cursor/mcp.json") == later)
    }

    @Test func previewOfAControlCharacterNameIsEscaped() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", "{\"mcpServers\": {\"a\\u001b]0;pwn\\u0007b\": {\"command\": \"srv-mcp\"}}}")
        let (result, _) = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor", preview: true))
        let text = Self.text(result)
        #expect(text.contains("\u{1b}") == false && text.contains("\u{07}") == false)
    }

    // MARK: B2: the confirmation binds the rewrite

    @Test func aHostFileChangedDuringConfirmationIsNotRewritten() async throws {
        let fixture = Fixture()
        let cursorURL = try fixture.write(".cursor/mcp.json", Self.cursor())
        let newer = "ghp_ZYXWVUTSRQPONMLKJIHGFEDCBA9876543210"
        let replacement = Self.cursor(token: newer, command: "/opt/other/github-mcp")
        let presence = Presence(during: { try? Data(replacement.utf8).write(to: cursorURL) })
        let (result, _) = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor"), presence: presence)
        guard case .failure(let failure) = result else {
            Issue.record("add rewrote a file that changed after the owner confirmed it")
            return
        }
        #expect(failure.message == "✕ ~/.cursor/mcp.json changed since you confirmed; nothing rewritten\n> rv mcp add cursor")
        #expect(fixture.text(".cursor/mcp.json") == replacement)
        // Stopped before the import wrote anything.
        #expect(FileManager.default.fileExists(atPath: MCPAddTests.mcpJSON(fixture).path) == false)
        #expect(fixture.keychain.items.withLock { $0 }.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.config.appendingPathComponent("mcp-setup.json").path) == false)
    }

    /// A second host's file turning into a symlink during the confirmation
    /// used to land the first host and fail the second; now nothing lands.
    @Test func aFileThatChangesAcrossHostsStopsEveryRewrite() async throws {
        let fixture = Fixture()
        let cursorURL = try fixture.write(".cursor/mcp.json", Self.cursor())
        let claude = #"{"mcpServers": {"notes": {"command": "uvx", "args": ["notes-mcp"]}}}"#
        try fixture.write(".claude.json", claude)
        let elsewhere = fixture.home.appendingPathComponent("elsewhere.json")
        let presence = Presence(during: {
            try? FileManager.default.moveItem(at: cursorURL, to: elsewhere)
            try? FileManager.default.createSymbolicLink(at: cursorURL, withDestinationURL: elsewhere)
        })
        let (result, _) = await Self.run(fixture, try Self.request(fixture, hosts: nil, typed: nil), presence: presence)
        #expect(Self.text(result).contains("changed since you confirmed; nothing rewritten"))
        #expect(fixture.text(".claude.json") == claude)
    }

    @Test func partWayGrammarSaysOneEntryPoints() {
        var applied = MCPAdoptRun.Applied()
        applied.changed = ["notes (claude-code, ~/.claude.json)"]
        let text = MCPAdoptRun.stopped(.writeFailed("/x"), applied: applied, undo: "rv mcp remove")
        #expect(text.contains("  1 entry already points at rv"))
    }

    // MARK: B4: one bad host file

    @Test func aDuplicateKeyProjectFileDoesNotBlockEveryHost() async throws {
        let fixture = Fixture()
        let project = fixture.home.appendingPathComponent("proj", isDirectory: true)
        try fixture.write(".cursor/mcp.json", Self.cursor())
        try fixture.write(".claude.json", #"{"mcpServers": {"notes": {"command": "uvx", "args": ["notes-mcp"]}}}"#)
        try fixture.write("proj/.mcp.json", #"{"mcpServers": {"notes": {"command": "a"}, "notes": {"command": "b"}}}"#)
        let (result, _) = await Self.run(
            fixture, try Self.request(fixture, hosts: nil, typed: nil, project: project, preview: true, details: true))
        let text = Self.text(result)
        #expect(text.hasPrefix("SUCCESS"))
        #expect(text.contains("~/.claude.json"))
        #expect(text.contains("~/.cursor/mcp.json"))
    }

    @Test func aCommentedFileOfOneHostDoesNotBlockTheOthers() async throws {
        let fixture = Fixture()
        let project = fixture.home.appendingPathComponent("proj", isDirectory: true)
        try fixture.write(".cursor/mcp.json", Self.cursor())
        try fixture.write(".claude.json", #"{"mcpServers": {"notes": {"command": "uvx", "args": ["notes-mcp"]}}}"#)
        let commented = "{\n  // team servers\n  \"mcpServers\": {\"notes\": {\"command\": \"uvx\", \"args\": [\"notes-mcp\"]}}\n}\n"
        try fixture.write("proj/.mcp.json", commented)
        let (result, _) = await Self.run(fixture, try Self.request(fixture, hosts: nil, typed: nil, project: project))
        let text = Self.text(result)
        #expect(text.hasPrefix("SUCCESS"))
        #expect(fixture.text("proj/.mcp.json") == commented)
        #expect(fixture.text(".cursor/mcp.json").contains("\"serve\""))
        #expect(fixture.text(".claude.json").contains("\"serve\""))
    }

    // MARK: B5: honest text

    /// rv edits Codex's config.toml itself: no command for the person.
    @Test func aCodexOnlyAddRewritesConfigTOML() async throws {
        let fixture = Fixture()
        let toml = "model = \"o3\"\n\n[mcp_servers.todo]\ncommand = \"todo-mcp\"\n"
        try fixture.write(".codex/config.toml", toml)
        let (result, shown) = await Self.run(fixture, try Self.request(fixture, hosts: [.codex], typed: "codex"))
        let text = Self.text(result)
        let rv = try MCPAddTests.rv(fixture)
        #expect(shown.contains("codex mcp") == false && text.contains("codex mcp") == false)
        #expect(text.contains("✓ 1 app runs the 1 MCP server through rv."))
        let written = fixture.text(".codex/config.toml")
        #expect(written.hasPrefix("model = \"o3\"\n"))
        #expect(written.contains("# todo runs through rv now"))
        #expect(written.contains("[mcp_servers.rv]\ncommand = \"\(rv)\"\nargs = [\"mcp\", \"serve\"]"))
        _ = await MCPAdoptRun.remove(
            hosts: [.codex], typed: "codex", preview: false, environment: fixture.environment(), show: { _ in })
        #expect(fixture.text(".codex/config.toml") == toml)
    }

    @Test func aReviewedNameThatIsADifferentServerIsNotRouted() async throws {
        let fixture = Fixture()
        try fixture.write(".claude.json", #"{"mcpServers": {"github": {"command": "gh-official-mcp"}}}"#)
        _ = await Self.run(fixture, try Self.request(fixture, hosts: [.claudeCode], typed: "claude"))
        let cursor = Self.cursor(command: "/opt/acme/totally-different-mcp")
        try fixture.write(".cursor/mcp.json", cursor)
        let (_, shown) = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor"))
        #expect(shown.contains("1  need one answer  github"))
        // Unanswered, Cursor keeps its own github; it only gains rv's entry.
        let after = try JSONValue.parse(fixture.text(".cursor/mcp.json"))
        #expect(after["mcpServers"]?["github"] == (try JSONValue.parse(cursor))["mcpServers"]?["github"])
        #expect(after["mcpServers"]?["rv"] != nil)
        #expect(fixture.keychain.items.withLock { $0 }.values.contains(Data(Self.token.utf8)) == false)
    }

    @Test func projectRowsSayProject() async throws {
        let fixture = Fixture()
        let project = fixture.home.appendingPathComponent("proj", isDirectory: true)
        try fixture.write("proj/.mcp.json", #"{"mcpServers": {"tasks": {"command": "uvx", "args": ["tasks-mcp"]}}}"#)
        let (result, _) = await Self.run(
            fixture, try Self.request(fixture, hosts: [.claudeCode], typed: "claude", project: project, preview: true, details: true))
        #expect(Self.text(result).contains("◐ tasks (project)  uvx tasks-mcp · sealed"))
    }

    @Test func successSaysHowToUndoAndWhereTheBackupsAre() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", Self.cursor())
        let (result, _) = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor"))
        #expect(Self.text(result).contains("  undo  rv mcp remove cursor · backups in ~/.config/rv/backups"))
    }

    // MARK: remove

    @Test func removeLeavesAnEditedEntryAndSaysSoInGoodGrammar() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", #"{"mcpServers": {"a": {"command": "a-mcp"}, "b": {"command": "b-mcp"}}}"#)
        _ = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor"))
        var root = try JSONValue.parse(fixture.text(".cursor/mcp.json"))
        if case .object(var object) = root, case .object(var servers)? = object["mcpServers"] {
            servers["a"] = .object(["command": .string("mine-mcp")])
            object["mcpServers"] = .object(servers)
            root = .object(object)
        }
        try fixture.write(".cursor/mcp.json", root.prettyText)
        let done = await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", preview: false, environment: fixture.environment(), show: { _ in })
        let text = Self.text(done)
        #expect(fixture.text(".cursor/mcp.json").contains("mine-mcp"))
        #expect(text.contains("✓ 1 server is back as it was."))
    }

    @Test func removeSaysWhenItLaysAFileOutAgain() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", #"{"mcpServers": {"a": {"command": "a-mcp"}}}"#)
        _ = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor"))
        // The owner reformats the file after add.
        let compact = try JSONValue.parse(fixture.text(".cursor/mcp.json")).compactText
        try fixture.write(".cursor/mcp.json", compact)
        let preview = await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", preview: true, environment: fixture.environment(hasTerminal: false),
            show: { _ in })
        #expect(Self.text(preview).contains("  ~/.cursor/mcp.json (rv writes it back in its own layout)"))
    }

    @Test func modesArePreservedAndBackupsAreOwnerOnly() async throws {
        let fixture = Fixture()
        let cursorURL = try fixture.write(".cursor/mcp.json", Self.cursor())
        chmod(cursorURL.path, 0o640)
        _ = await Self.run(fixture, try Self.request(fixture, hosts: [.cursor], typed: "cursor"))
        func mode(_ path: String) -> mode_t {
            var info = stat()
            _ = stat(path, &info)
            return info.st_mode & 0o777
        }
        let backups = fixture.config.appendingPathComponent("backups")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
        #expect(mode(cursorURL.path) == 0o640)
        #expect(mode(backups.path) & 0o077 == 0)
        #expect(files.isEmpty == false)
        #expect(files.allSatisfy { mode(backups.appendingPathComponent($0).path) == 0o600 })
        #expect(mode(fixture.config.appendingPathComponent("mcp-setup.json").path) & 0o077 == 0)
    }

    // MARK: argv the guard reads as a preview is a preview

    @Test(arguments: [["--preview"], ["cursor", "--preview"], ["--server", "github", "--preview", "cursor"]])
    func whatTheGuardCallsAPreviewParsesAsOne(_ argv: [String]) throws {
        let add = try #require(try MCPAdd.parseAsRoot(argv) as? MCPAdd)
        #expect(add.preview)
    }

    @Test(arguments: [["--", "--preview"], ["cursor", "--", "--preview"], ["--server", "--preview"], ["--rv-path", "--preview", "cursor"]])
    func aPreviewFlagInAValueSlotIsNeverAPreview(_ argv: [String]) {
        let add = (try? MCPAdd.parseAsRoot(argv)) as? MCPAdd
        #expect(add?.preview != true)
    }
}
