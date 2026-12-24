import Foundation
import RVDomain
import RVIsolation
import Testing
@testable import RVMCP
@testable import RVSecrets

private typealias JSONValue = RVMCP.JSONValue

/// What `rv mcp add --preview` (which an agent may run) prints for odd host
/// entries, and what the import does with values the name and token shape
/// alone would miss. The secret stand-in is a short word, so no token-shape
/// heuristic can be what hides it.
@Suite("MCP adoption: masking and odd entries")
struct MCPAdoptionMaskingTests {
    static let secret = "hunter2pw"

    static let cursor = MCPHostFile(
        host: .cursor, scope: .user, path: URL(fileURLWithPath: "/rv-adoption-mask/.cursor/mcp.json"),
        format: .json(keyPath: ["mcpServers"], lenient: false, opencode: false))

    @Test(arguments: [
        #"{"command":"srv","args":["--token","hunter2pw",1]}"#,
        #"{"command":"srv","args":["--password","hunter2pw",null]}"#,
        #"{"command":"srv","args":["--api-key","hunter2pw",true]}"#,
        #"{"command":"srv","args":[["--token","hunter2pw"]]}"#,
        #"{"command":"srv --api-key hunter2pw"}"#,
        #"{"command":"srv --token=hunter2pw"}"#,
        #"{"command":"srv","description":"password=hunter2pw"}"#,
        #"{"command":"srv","cwd":"/srv/token=hunter2pw"}"#,
        #"{"command":"srv","cwd":"/srv/a password=hunter2pw"}"#,
        #"{"command":["srv","--token","hunter2pw"]}"#,
        #"{"command":["srv",1,"hunter2pw"]}"#,
        #"{"url":["https://x.example/?token=hunter2pw"]}"#,
        #"{"command":"srv","args":["postgres://u:hunter2pw@db/prod"]}"#,
        #"{"command":"srv","args":["postgres://u:hunter2pw@db/prod",0]}"#,
        #"{"command":"srv","args":["--token","hunter2pw"]}"#,
        #"{"command":"srv","env":{"X":"hunter2pw"}}"#,
        #"{"command":"srv","extra":{"note":"hunter2pw"}}"#,
        #"{"command":"srv","description":"my token is hunter2pw"}"#,
    ])
    func previewNeverShowsTheSecret(_ json: String) throws {
        let text = MCPAdoption.shownEntry("srv", try JSONValue.parse(json))
        #expect(text.contains(Self.secret) == false, "\(json) -> \(text)")
    }

    @Test func plainSettingsStayReadable() throws {
        let text = MCPAdoption.shownEntry(
            "srv", try JSONValue.parse(#"{"command":"srv --port 8080","cwd":"/srv/app","description":"team notes"}"#))
        #expect(text == #""srv": {"command":"srv --port 8080","cwd":"/srv/app","description":"team notes"}"#)
    }

    /// Args that are not all text would be dropped by the import, so the
    /// server would start without them: rv leaves it, and says why.
    @Test func argsThatAreNotAllTextAreLeftWithTheReason() throws {
        let object = try #require(try JSONValue.parse(#"{"command":"srv","args":["--token","hunter2pw",1]}"#).objectValue)
        let entry = try #require(MCPInventory.standardEntry(name: "srv", object: object, file: Self.cursor))
        #expect(entry.unreadable == MCPInventory.argsNotText)
        let plan = MCPImport.plan(entries: [entry], configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        #expect(plan.servers.isEmpty)
        #expect(plan.skipped.map(\.reason) == [MCPInventory.argsNotText])
        let survey = MCPAdoption.survey(
            entries: [entry], configuration: MCPConfiguration(), secrets: SecretsConfiguration(), rvExecutable: "/nonexistent/rv")
        #expect(survey.rows.map(\.verdict) == [.leave(MCPInventory.argsNotText)])
        #expect(survey.routes.isEmpty)
    }

    /// Passwords the name and token shape miss stay literal (the trust
    /// review shows them for signing), and the import says so.
    @Test(arguments: [
        ("DATABASE_URL", "postgres://admin:hunter2pw@db.example/prod"),
        ("CONN", "Server=db;User Id=sa;Password=hunter2pw;"),
    ])
    func connectionStringPasswordsAreNamedAsStayingInMCPJSON(_ name: String, _ value: String) {
        let entry = MCPHostEntry(
            host: .cursor, scope: .user, configPath: "/x", name: "db", transport: .stdio(command: "npx", args: ["db-mcp"]),
            environment: [name: value], headers: [:], isDisabled: false)
        let plan = MCPImport.plan(entries: [entry], configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        #expect(plan.notes == [
            "db: \(name) holds a password, which stays in mcp.json in plaintext; rv secrets add \(name) moves it into rv's keys",
        ])
        #expect(plan.notes.joined().contains("hunter2pw") == false)
    }

    /// A `+srv` URL with a password is refused outright, so its password
    /// is never written anywhere.
    @Test func aSrvURLPasswordIsNeverLiteralInMCPJSON() {
        let entry = MCPHostEntry(
            host: .cursor, scope: .user, configPath: "/x", name: "db", transport: .stdio(command: "npx", args: ["db-mcp"]),
            environment: ["MONGODB_URI": "mongodb+srv://admin:hunter2pw@cluster0.example.net"], headers: [:], isDisabled: false)
        let plan = MCPImport.plan(entries: [entry], configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        #expect(plan.servers.allSatisfy { $0.environment["MONGODB_URI"] == nil })
    }

    @Test func plainEnvironmentValuesStayInMCPJSON() {
        let entry = MCPHostEntry(
            host: .cursor, scope: .user, configPath: "/x", name: "db", transport: .stdio(command: "npx", args: ["db-mcp"]),
            environment: ["DB_HOST": "postgres://db.example/prod", "MODE": "read-only"], headers: [:], isDisabled: false)
        let plan = MCPImport.plan(entries: [entry], configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        #expect(plan.servers.first?.environment == ["DB_HOST": "postgres://db.example/prod", "MODE": "read-only"])
        #expect(plan.secrets.isEmpty)
        #expect(plan.notes.isEmpty)
    }

    /// mcp.json already has a `github`, but the host's `github` runs
    /// something else: rv does not point the host at the wrong server.
    @Test func aReviewedNameThatIsADifferentServerIsLeft() {
        var configuration = MCPConfiguration()
        configuration.servers = [MCPServerDefinition(name: "github", command: "gh-official-mcp")]
        let different = MCPHostEntry(
            host: .cursor, scope: .user, configPath: "/x", name: "github",
            transport: .stdio(command: "/opt/acme/other-mcp", args: []))
        let same = MCPHostEntry(
            host: .claudeCode, scope: .user, configPath: "/y", name: "github",
            transport: .stdio(command: "gh-official-mcp", args: []))
        let survey = MCPAdoption.survey(
            entries: [different, same], configuration: configuration, secrets: SecretsConfiguration(),
            rvExecutable: "/nonexistent/rv")
        #expect(survey.rows.map(\.verdict) == [.leave("it isn't the github rv already runs"), .adopt(.reviewed)])
        #expect(survey.rows.first?.conflict == .clash(rvs: "gh-official-mcp"))
        #expect(survey.routes == [.claudeCode: ["github"]])
    }

    /// Two remote servers on one host are different servers when their
    /// paths differ (`/tenantA`, `/tenantB`).
    @Test func aRemoteOnAnotherPathIsADifferentServer() throws {
        var configuration = MCPConfiguration()
        let url = try #require(URL(string: "https://mcp.example.com/tenantA"))
        configuration.servers = [MCPServerDefinition(name: "wax", remote: MCPRemoteServer(url: url))]
        func entry(_ url: String) -> MCPHostEntry {
            MCPHostEntry(host: .cursor, scope: .user, configPath: "/x", name: "wax", transport: .remote(url: url))
        }
        let server = try #require(configuration.server(named: "wax"))
        #expect(MCPAdoption.isSameServer(entry("https://mcp.example.com/tenantA"), server))
        #expect(MCPAdoption.isSameServer(entry("https://mcp.example.com/tenantA/"), server))
        #expect(MCPAdoption.isSameServer(entry("https://mcp.example.com/tenantB"), server) == false)
    }

    /// A one-string command line's flags are masked in the row too.
    @Test func aOneStringCommandRowMasksItsFlags() {
        let entry = MCPHostEntry(
            host: .cursor, scope: .user, configPath: "/x", name: "srv",
            transport: .stdio(command: "srv-mcp --api-key hunter2pw", args: []))
        let row = MCPInventoryRow.row(entry, configuration: MCPConfiguration(), rvExecutable: "/nonexistent/rv")
        #expect(row.display == "srv-mcp --api-key <redacted>")
        #expect(row.plaintextCredentials == ["--api-key"])
    }

    /// A VS Code file with comments (which VS Code allows) cannot be
    /// rewritten without losing them: its entries are left, and Cursor is
    /// still planned.
    @Test func aFileRvWillNotRewriteLeavesOnlyItsOwnEntries() throws {
        let home = URL(fileURLWithPath: "/rv-adoption-mask-home", isDirectory: true)
        let project = URL(fileURLWithPath: "/rv-adoption-mask-home/proj", isDirectory: true)
        let files = MCPHostFile.all(home: home, project: project, environment: [:])
        let cursor = try #require(files.first { $0.host == .cursor && $0.scope == .user })
        let vscode = try #require(files.first { $0.host == .vscode && $0.scope == .user })
        let texts = [
            cursor.path.path: #"{"mcpServers": {"notes": {"command": "uvx", "args": ["notes-mcp"]}}}"#,
            vscode.path.path: "{\n  // team servers\n  \"servers\": {\"tasks\": {\"command\": \"uvx\", \"args\": [\"tasks-mcp\"]}}\n}\n",
        ]
        let read: (URL) -> MCPInventory.HostFile = { url in texts[url.path].map { .data(Data($0.utf8)) } ?? .missing }
        let inventory = MCPInventory.discover(home: home, project: project, environment: [:], read: read)
        let planned = try MCPAdoption.plan(
            entries: inventory.entries, configuration: MCPConfiguration(), secrets: SecretsConfiguration(),
            rvExecutable: "/nonexistent/rv", files: files, rvPath: "/usr/local/bin/rv", read: read
        ).get()
        let tasks = try #require(planned.survey.rows.first { $0.name == "tasks" })
        guard case .leave(let reason) = tasks.verdict else {
            Issue.record("tasks was not left: \(tasks.verdict)")
            return
        }
        #expect(reason.contains("comments"))
        #expect(planned.survey.imports.servers.map(\.name) == ["notes"])
        #expect(planned.preview.paths == [cursor.path.path])
        #expect(planned.preview.unwritable.keys.sorted() == [vscode.path.path])
    }
}
