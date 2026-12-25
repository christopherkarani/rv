import Foundation
import RVIsolation
import RVMCP
import Testing
@testable import RVCLI
@testable import RVSecrets

/// Byte-for-byte pins on the text `rv mcp list`, `check`, `pending` and
/// `trust` print. They were recorded before the text moved out of RVCLI, so
/// a later move or split that changes a byte fails here.
@Suite("rv mcp text goldens")
struct MCPTextGoldenTests {
    static let home = URL(fileURLWithPath: "/home/o", isDirectory: true)

    static func row(
        _ name: String, status: String, host: String = "cursor", scope: String = "user",
        configPath: String = "/home/o/.cursor/mcp.json", command: String = "npx srv",
        environmentNames: [String] = [], headerNames: [String] = [], plaintextCredentials: [String] = [],
        offReason: String? = nil, next: String? = nil
    ) -> MCPInventoryReport.Row {
        MCPInventoryReport.Row(
            host: host, scope: scope, configPath: configPath, name: name, status: status, command: command,
            environmentNames: environmentNames, headerNames: headerNames, plaintextCredentials: plaintextCredentials,
            governedServer: status == "governed" || status == "off" ? name : nil, offReason: offReason, next: next)
    }

    static let failingReport = MCPInventoryReport(
        servers: 3, direct: 1, blocked: 1, integrity: "untrusted",
        integrityProblem: "mcp.json changed outside rv",
        rows: [
            row("wax", status: "governed", command: "/home/o/bin/rv mcp serve --server wax"),
            row(
                "ink", status: "off", offReason: "off · mcp.json is untrusted", next: "rv mcp trust"),
            row(
                "evil\u{1B}[2J$(x)", status: "bypass", scope: "project", configPath: "/srv/p/.cursor/mcp.json",
                command: "node a.js",
                environmentNames: ["A", "B", "C", "D", "E", "F"], headerNames: ["Authorization"],
                plaintextCredentials: ["GITHUB_TOKEN"]),
            row("raw", status: "unreviewed", host: "claude", configPath: "/home/o/.claude.json"),
            row("gone", status: "dangling", host: "claude", configPath: "/home/o/.claude.json"),
            row("nope", status: "blocked", host: "claude", configPath: "/home/o/.claude.json"),
            row("plain", status: "direct", host: "claude", configPath: "/home/o/.claude.json"),
        ],
        problems: [MCPInventoryReport.Problem(path: "/home/o/.config/rv/mcp.json", message: "wax has no sandbox\u{7}")],
        sandboxAudit: ["wax"], sandboxAuditIgnored: ["ink"])

    static let passingReport = MCPInventoryReport(
        servers: 1, direct: 0, blocked: 0, integrity: "trusted", integrityProblem: nil,
        rows: [row("wax", status: "governed", plaintextCredentials: ["KEY"])], problems: [])

    static let emptyReport = MCPInventoryReport(
        servers: 0, direct: 0, blocked: 0, integrity: "none", integrityProblem: nil, rows: [], problems: [])

    static let pending = [
        MCPPendingRow(
            id: "a1", server: "fs", tool: "write_file", argumentKeys: ["path", "contents"], argumentKeysBound: true,
            requestedAt: Date(timeIntervalSince1970: 1_800_000_000)),
        MCPPendingRow(
            id: "b2", server: "fs", tool: "list", argumentKeys: [], argumentKeysBound: true,
            requestedAt: Date(timeIntervalSince1970: 1_800_000_060)),
        MCPPendingRow(
            id: "c\u{202E}3", server: "x", tool: "y", argumentKeys: [], argumentKeysBound: false,
            requestedAt: Date(timeIntervalSince1970: 1_800_000_120)),
    ]

    static let trustJSON = #"""
        {"version":1,"toolMode":"search",
         "servers":[
          {"name":"fs","command":"npx","args":["-y","@m/fs","/tmp\nx"],"description":"files\u202e",
           "env":{"LOG":"1"},"secrets":{"TOKEN":"FS_TOKEN"},
           "tools":{"allow":["read_*"],"ask":["write_file"],"deny":["rm"]},
           "sandbox":{"network":false,"writable":["/tmp/fs"],"hosts":["api.example.com"],
                      "allowed_ips":{"api.example.com":["10.0.0.0/8"]},"enforcement":"audit"}},
          {"name":"api","url":"https://mcp.example/mcp?region=eu","headers":{"Authorization":"Bearer ${secret:API}"}},
          {"name":"bare","command":"bare-srv"}
         ],
         "direct":["dx"],"blocked":["bx"]}
        """#

    static func trustConfiguration() throws -> MCPConfiguration {
        try MCPConfiguration.decode(Data(trustJSON.utf8)).get()
    }
    /// The write paths serve discloses for `fs` on this platform.
    static func fsWritable() throws -> String {
        let fs = try #require(try trustConfiguration().servers.first { $0.name == "fs" })
        return MCPReview.quotedReviewFields(MCPSandbox.disclosedWritePaths(server: fs.name, policy: try #require(fs.sandbox)))
    }

    /// Lines joined by newlines; `trailing` adds the final one.
    static func text(_ lines: [String], trailing: Bool = false) -> String {
        lines.joined(separator: "\n") + (trailing ? "\n" : "")
    }

    @Test func goldenListFailing() throws {
        let expected = Self.text([
            "◆ rv mcp · mcp.json: 3 gateway, 1 direct, 1 blocked",
            "",
            "  cursor (user, ~/.cursor/mcp.json)",
            "    wax                governed    /home/o/bin/rv mcp serve --server wax",
            "    ink                off         npx srv",
            "                       ✕ off · mcp.json is untrusted",
            "",
            "  cursor (project, /srv/p/.cursor/mcp.json)",
            "    evil\\u001b[2J$(x)  bypass      node a.js",
            "                       env A, B, C, D +2 more · headers Authorization · plaintext credential: GITHUB_TOKEN",
            "",
            "  claude (user, ~/.claude.json)",
            "    raw                unreviewed  npx srv",
            "    gone               dangling    npx srv",
            "    nope               blocked     npx srv",
            "    plain              direct      npx srv",
            "",
            "  7 host entries in 3 files: 1 governed, 1 off, 1 direct, 1 bypass, 1 unreviewed, 1 blocked, 1 dangling",
            "problem: ~/.config/rv/mcp.json: wax has no sandbox\\u0007",
            "warning: mcp.json changed outside rv",
            "warning: wax sandbox.hosts is in audit mode: other hosts are allowed and logged (`rv audit tail --kind egress.observed`)",
            "note: ink asks for sandbox audit mode, but organization policy or an untrusted mcp.json keeps it off; sandbox.hosts is enforced",
            "",
            "> rv mcp trust",
        ], trailing: true)
        #expect(MCPRun.listText(Self.failingReport, home: Self.home) == expected)
    }

    @Test func goldenListPassing() throws {
        let expected = Self.text([
            "◆ rv mcp · mcp.json: 1 gateway, 0 direct, 0 blocked",
            "",
            "  cursor (user, ~/.cursor/mcp.json)",
            "    wax  governed    npx srv",
            "         plaintext credential: KEY",
            "",
            "  1 host entry in 1 file: 1 governed",
        ], trailing: true)
        #expect(MCPRun.listText(Self.passingReport, home: Self.home) == expected)
    }

    @Test func goldenListEmpty() throws {
        let expected = Self.text([
            "◆ rv mcp · mcp.json: 0 gateway, 0 direct, 0 blocked",
            "",
            "> Nothing here yet. Add one: rv mcp add",
        ], trailing: true)
        #expect(MCPRun.listText(Self.emptyReport, home: Self.home) == expected)
    }

    @Test func goldenCheckFailing() throws {
        let expected = Self.text([
            "untrusted  mcp.json changed outside rv",
            "  Fix: run `rv mcp trust`; it shows every server, host and range before you sign",
            "off  ink  cursor ~/.cursor/mcp.json",
            "  ✕ off · mcp.json is untrusted",
            "bypass  evil\\u001b[2J$(x)  cursor /srv/p/.cursor/mcp.json",
            "  rv has a definition, but this host runs it directly; run `rv mcp setup`",
            "  Fix: `rv mcp add cursor --server \"evil\\\\u001b[2J\\$(x)\"`",
            "unreviewed  raw  claude ~/.claude.json",
            "  not reviewed; `rv mcp import` it, add it to direct, or block it",
            "  Fix: `rv mcp add claude --server \"raw\"`",
            "dangling  gone  claude ~/.claude.json",
            "  routes through rv, but mcp.json has no such server",
            "  Fix: `rv mcp setup --host claude --server \"gone\" --undo`, or define \"gone\" in mcp.json",
            "blocked  nope  claude ~/.claude.json",
            "  blocked by mcp.json",
            "  Fix: remove \"nope\" from \"blocked\" in mcp.json to review it",
            "direct  plain  claude ~/.claude.json",
            "  runs outside rv (mcp.json direct); import it through rv or disable it",
            "problem: ~/.config/rv/mcp.json: wax has no sandbox\\u0007",
            "7 host entries in 3 files: 1 governed, 1 off, 1 direct, 1 bypass, 1 unreviewed, 1 blocked, 1 dangling",
            "warning: 1 host entry holds plaintext credentials (evil\\u001b[2J$(x)); `rv mcp import` moves them into rv secrets",
            "warning: wax sandbox.hosts is in audit mode: other hosts are allowed and logged (`rv audit tail --kind egress.observed`)",
            "note: ink asks for sandbox audit mode, but organization policy or an untrusted mcp.json keeps it off; sandbox.hosts is enforced",
            "> rv mcp trust",
        ], trailing: true)
        #expect(MCPReview.checkText(Self.failingReport, home: Self.home) == expected)
    }

    @Test func goldenCheckPassing() throws {
        let expected = Self.text([
            "ok: every MCP server is governed by rv, allowed direct, or disabled (1 checked)",
            "warning: 1 host entry holds plaintext credentials (wax); `rv mcp import` moves them into rv secrets",
        ], trailing: true)
        #expect(MCPReview.checkText(Self.passingReport, home: Self.home) == expected)
    }

    @Test func goldenPending() throws {
        let expected = Self.text([
            "a1  fs write_file  arguments \"path\", \"contents\"  2027-01-15T08:00:00Z",
            "b2  fs list  no arguments  2027-01-15T08:01:00Z",
            "c\\u202e3  x y  arguments changed outside rv  2027-01-15T08:02:00Z",
            "approve in your own terminal with `rv mcp approve <id>` (once) or `--always`; refuse with `rv mcp deny <id>`",
            "approving needs you present: \(OwnerAuthWording.method). A pseudo-terminal cannot approve",
            "the confirmation code is in the terminal where the agent runs; an agent retry keeps the same code",
        ], trailing: true)
        #expect(MCPReview.pendingText(Self.pending, ownerAuthMethod: OwnerAuthWording.method) == expected)
    }

    @Test func goldenPendingEmpty() throws {
        let expected = Self.text([
            "no MCP tool calls are waiting for approval",
            "",
        ])
        #expect(MCPReview.pendingText([], ownerAuthMethod: OwnerAuthWording.method) == expected)
    }

    @Test func goldenTrust() throws {
        let expected = Self.text([
            "mcp.json: default deny for tools without a rule",
            "  unlisted tools deny; local servers need a sandbox; network only through sandbox.hosts",
            "  tool mode search: clients see only rv_search_tools and rv_call_tool",
            "  fs: \"npx\", \"-y\", \"@m/fs\", \"/tmp\\\\nx\"",
            "    command: npx",
            "    argument: -y",
            "    argument: @m/fs",
            "    argument: /tmp\\nx",
            "    description: files\\u{202E}",
            "    LOG=1",
            "    TOKEN → secret FS_TOKEN",
            "    env LOG=1",
            "    secret TOKEN=FS_TOKEN",
            "    allow \"read_*\"",
            "    ask \"write_file\"",
            "    deny \"rm\"",
            "    allow read_*",
            "    ask write_file",
            "    deny rm",
            "    writable: /tmp/fs",
            "    host api.example.com",
            "    allowed_ips api.example.com 10.0.0.0/8",
            "    sandbox enforcement audit",
            "    sandbox network false",
            "    sandbox writable \(try Self.fsWritable())",
            "    allow read_* · ask write_file · deny rm · other tools deny · network only to api.example.com · private networks for api.example.com (loosens public-only) · audit: other hosts are allowed and logged",
            "  api: https://mcp.example/mcp?region=eu (remote, streamable HTTP)",
            "    Authorization: Bearer ${secret:API}",
            "    Authorization → secret API",
            "    remote https://mcp.example/… (http)",
            "    header Authorization: Bearer ${secret:API}",
            "    other tools deny",
            "  bare: \"bare-srv\"",
            "    command: bare-srv",
            "    no sandbox",
            "    other tools deny · no sandbox",
            "  direct: \"dx\"",
            "  blocked: \"bx\"",
        ])
        #expect(MCPReview.trustReview(try Self.trustConfiguration()) == expected)
    }

    @Test func goldenTrustSecretsUnreadable() throws {
        let expected = Self.text([
            "mcp.json: default deny for tools without a rule",
            "  unlisted tools deny; local servers need a sandbox; network only through sandbox.hosts",
            "  tool mode search: clients see only rv_search_tools and rv_call_tool",
            "  fs: \"npx\", \"-y\", \"@m/fs\", \"/tmp\\\\nx\"",
            "    command: npx",
            "    argument: -y",
            "    argument: @m/fs",
            "    argument: /tmp\\nx",
            "    description: files\\u{202E}",
            "    LOG=1",
            "    TOKEN → secret FS_TOKEN",
            "    env LOG=1",
            "    secret TOKEN=FS_TOKEN",
            "    allow \"read_*\"",
            "    ask \"write_file\"",
            "    deny \"rm\"",
            "    allow read_*",
            "    ask write_file",
            "    deny rm",
            "    writable: /tmp/fs",
            "    host api.example.com",
            "    allowed_ips api.example.com 10.0.0.0/8",
            "    sandbox enforcement audit",
            "    sandbox network false",
            "    sandbox writable \(try Self.fsWritable())",
            "    allow read_* · ask write_file · deny rm · other tools deny · network only to api.example.com · private networks for api.example.com (loosens public-only) · audit: other hosts are allowed and logged",
            "  api: https://mcp.example/mcp?region=eu (remote, streamable HTTP)",
            "    Authorization: Bearer ${secret:API}",
            "    Authorization → secret API",
            "    remote https://mcp.example/… (http)",
            "    header Authorization: Bearer ${secret:API}",
            "    other tools deny",
            "  bare: \"bare-srv\"",
            "    command: bare-srv",
            "    no sandbox",
            "    other tools deny · no sandbox",
            "  direct: \"dx\"",
            "  blocked: \"bx\"",
        ])
        #expect(MCPReview.trustReview(try Self.trustConfiguration(), secrets: .failure(.unreadable)) == expected)
    }

    @Test func goldenBindings() throws {
        let expected = Self.text([
            "  env LOG=1",
            "  secret TOKEN=FS_TOKEN",
            "  allow \"read_*\"",
            "  ask \"write_file\"",
            "  deny \"rm\"",
            "sandbox network false",
            "sandbox writable \(try Self.fsWritable())",
            "  remote https://mcp.example/… (http)",
            "  header Authorization: Bearer ${secret:API}",
            "no sandbox",
            "no sandbox",
        ])
        #expect(try Self.trustConfiguration().servers.flatMap { MCPReview.bindingLines($0, indent: "  ") + MCPReview.sandboxLines($0) }.joined(separator: "\n") == expected)
    }

    @Test func goldenShellQuoted() throws {
        #expect(MCPReview.shellQuotedReviewFields(["a b", "$(x)`y`\"z\\"]) == "\"a b\", \"\\$(x)\\`y\\`\\\"z\\\\\\\\\"")
    }

    @Test func goldenVisible() throws {
        #expect(MCPReview.visible("a\tb\rc\u{1B}d\u{202E}e\u{200B}f\ng") == "a\\tb\\rc\\u{001B}d\\u{202E}e\\u{200B}f\\ng")
        #expect(MCPReview.visible("a\u{85}b\u{E0001}c") == "a\\u{0085}b\\u{E0001}c")
        // Typed text never looks like a control, nor a blank like a space.
        #expect(MCPReview.visible(#"a\nb"#) == #"a\\nb"#)
        for scalar in ["\u{2800}", "\u{A0}", "\u{3000}", "\u{200D}"] {
            #expect(MCPReview.reviewConceals("a\(scalar)b"))
            for shown in [MCPReview.visible("a\(scalar)b"), MCPReview.reviewField("a\(scalar)b")] {
                #expect(shown.hasPrefix("a\\u"), "\(shown)")
                #expect(MCPReview.reviewConceals(shown) == false)
            }
        }
        #expect(MCPReview.visible("a b é") == "a b é")
        #expect(MCPReview.reviewField("a \"b\" é") == "a \"b\" é")
    }

    @Test func goldenDenied() throws {
        let expected = Self.text([
            "refused s\\u001b t",
            "",
        ])
        #expect(MCPReview.deniedLine(server: "s\u{1B}", tool: "t") == expected)
    }

    @Test func goldenPin() throws {
        #expect([MCPToolPinStatus.pinned, .changed, .new, .unverified].map(MCPReview.pinStatusText).joined(separator: "|") == "trusted|CHANGED since you trusted it|not yet trusted|not checked against your trusted tools")
    }
}
