import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// The box's own browser (Chris, 23 Dec 2026): what the Mac side decides,
/// and the service itself against a real Chromium where there is one.
@Suite("Box browser")
struct BoxBrowserTests {
    private static let project = "/Users/me/code/shop"

    private static func scratch() throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-browser-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: Sites and logins

    @Test("a login is for one website, by its full name", arguments: [
        ("staging.shop.com", "staging.shop.com"), ("https://Staging.Shop.com/orders?x=1", "staging.shop.com"),
        ("shop.com.", "shop.com"), ("shop.com:443", "shop.com"),
        ("localhost", nil), ("http://localhost:3000", nil), ("app.localhost", nil), ("127.0.0.1", nil), ("shop", nil),
        ("../../etc", nil), ("a.b", nil), ("shop.com:8443", nil), ("-x.com", nil), ("", nil), ("me@shop.com", nil),
    ] as [(String, String?)])
    func sites(typed: String, site: String?) {
        #expect(BoxBrowser.site(typed) == site)
    }

    @Test("logins are kept per project and site, for this user alone")
    func store() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let id = try #require(BoxProjectIdentity.id(forCanonicalProject: Self.project))
        let store = BoxBrowserLoginStore(stateRoot: root + "/", project: id)
        #expect(store.sites.isEmpty)
        #expect(store.set("staging.shop.com", login: Data("one".utf8)))
        #expect(store.set("shop.com", login: Data("two".utf8)))
        #expect(store.set("staging.shop.com", login: Data("three".utf8)))
        #expect(store.sites == ["shop.com", "staging.shop.com"])
        #expect(store.login("staging.shop.com") == Data("three".utf8))
        let folder = "\(root)/browser-logins/\(id.rawValue)"
        for (path, mode) in [(folder, 0o700), ("\(root)/browser-logins", 0o700), ("\(folder)/shop.com.json", 0o600)] {
            let found = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
            #expect(found == mode, "\(path)")
        }
        #expect(store.set("shop.com", login: nil))
        #expect(store.sites == ["staging.shop.com"])
        #expect(store.set("../outside.com", login: Data()) == false)
        #expect(store.login("../../x.com") == nil)
        // Another project's box has none of them.
        let other = try #require(BoxProjectIdentity.id(forCanonicalProject: "/Users/me/code/other"))
        #expect(BoxBrowserLoginStore(stateRoot: root, project: other).sites.isEmpty)
    }

    // MARK: What each agent's box starts

    private static func home(_ files: [String: String]) throws -> String {
        let home = try scratch()
        for (path, text) in files {
            let folder = (("\(home)/\(path)") as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try text.write(toFile: "\(home)/\(path)", atomically: true, encoding: .utf8)
        }
        return home
    }

    private static let gateway = #"""
        {"version": 1, "servers": [
          {"name": "wax", "command": "/Users/me/.local/bin/wax-mcp"},
          {"name": "playwright", "command": "npx", "args": ["@playwright/mcp@latest", "--extension", "--user-data-dir=/Users/me/p", "--headless"]},
          {"name": "open-computer-use", "command": "open-computer-use", "args": ["mcp"]},
          {"name": "browsermcp", "command": "npx", "args": ["@browsermcp/mcp@latest"]}
        ]}
        """#

    @Test("browser servers open the box's Chromium, without words about the Mac's", arguments: [
        (["@playwright/mcp@latest"], ["-y", "@playwright/mcp@latest"]),
        (["-y", "chrome-devtools-mcp@latest", "--browserUrl", "http://127.0.0.1:9222", "--isolated"], ["-y", "chrome-devtools-mcp@latest", "--isolated"]),
        (["@playwright/mcp", "--browser=chrome", "--viewport-size", "390,844"], ["-y", "@playwright/mcp", "--viewport-size", "390,844"]),
        (["@playwright/mcp", "--extension", "--caps", "vision"], ["-y", "@playwright/mcp", "--caps", "vision"]),
        (["@browsermcp/mcp"], nil), (["fetch-mcp"], nil),
    ] as [([String], [String]?)])
    func inBoxBrowser(typed: [String], kept: [String]?) {
        #expect(BoxMCPReach.inBoxBrowser(arguments: typed) == kept)
    }

    @Test("a Chromium the project downloads gets a way out it needs no password for", arguments: [
        (["HTTPS_PROXY=http://a:b@127.0.0.1:41000"], true),
        (["HTTPS_PROXY=http://a:b@127.0.0.1:41000", "all_proxy=http://127.0.0.1:9"], false),
        (["PATH=/bin"], false),
    ])
    func wayOut(environment: [String], added: Bool) {
        let chrome = ["PUPPETEER_EXECUTABLE_PATH", "CHROME_PATH", "CHROME_BIN"].map { "\($0)=/opt/google/chrome/chrome" }
        let applied = BoxBrowser.applied(to: environment)
        #expect(applied == environment + chrome + (added ? ["ALL_PROXY=http://127.0.0.1:61390"] : []))
        #expect(BoxBrowser.applied(to: applied) == applied)
        #expect(BoxBrowser.applied(to: ["CHROME_BIN=/mine"]).filter { $0.hasPrefix("CHROME_BIN=") } == ["CHROME_BIN=/mine"])
    }

    @Test("every agent gets the box's browser, and Playwright runs beside it", arguments: [
        BoxAgentLogin.claude, .codex, .agy, .opencode, .pi,
    ])
    func eachAgent(agent: BoxAgentLogin) throws {
        let home = try Self.home([".config/rv/mcp.json": Self.gateway])
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: agent, project: Self.project) == ["wax"])
        let entries = BoxMCPBridge.inBox(project: Self.project, hostHome: home, agent: agent, beside: ["wax"])
        #expect(entries.map(\.name) == ["playwright", "browser"])
        #expect(entries.first == .init(name: "playwright", command: "npx", arguments: ["-y", "@playwright/mcp@latest", "--headless"]))
        #expect(entries.last?.command == "python3")
        #expect(entries.last?.arguments.suffix(2) == ["/run/rv-browser/agent.sock", agent.rawValue])
    }

    @Test("the user's own browser servers move into the box from every agent's config")
    func ownConfigs() throws {
        let home = try Self.home([
            ".claude.json": #"{"mcpServers": {"pw": {"command": "npx", "args": ["@playwright/mcp"]}, "browser": {"command": "npx", "args": ["my-browser"]}}}"#,
            ".codex/config.toml": "[mcp_servers.dev]\ncommand = \"npx\"\nargs = [\"-y\", \"chrome-devtools-mcp@latest\"]\n",
            ".config/opencode/opencode.json": #"{"mcp": {"pw": {"type": "local", "command": ["npx", "@playwright/mcp"]}}}"#,
        ])
        defer { try? FileManager.default.removeItem(atPath: home) }
        func names(_ agent: BoxAgentLogin) -> [String] {
            BoxMCPBridge.inBox(project: Self.project, hostHome: home, agent: agent, beside: []).map(\.name)
        }
        // A server the user calls `browser` stays theirs.
        #expect(names(.claude) == ["pw"])
        #expect(names(.codex) == ["dev", "browser"])
        #expect(names(.opencode) == ["pw", "browser"])
        #expect(names(.pi) == ["browser"])
        // Off for everyone is off here too.
        try FileManager.default.createDirectory(atPath: "\(home)/.config/rv", withIntermediateDirectories: true)
        try #"{"everyone": ["pw"]}"#.write(toFile: "\(home)/.config/rv/mcp-off.json", atomically: true, encoding: .utf8)
        #expect(names(.opencode) == ["browser"])
    }

    @Test("what controls the Mac stays out until it is turned on for that folder")
    func heldBack() throws {
        let home = try Self.home([".config/rv/mcp.json": Self.gateway])
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(BoxMCPBridge.heldBack(hostHome: home, project: Self.project) == ["browsermcp", "open-computer-use", "playwright"])
        #expect(BoxMCPBridge.canTurnOn(hostHome: home, project: Self.project) == ["browsermcp", "open-computer-use"])
        try #"{"boxes": {"/Users/me/code/shop": ["open-computer-use", "playwright"]}}"#.write(
            toFile: "\(home)/.config/rv/mcp-off.json", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home, project: Self.project) == ["open-computer-use", "wax"])
        #expect(BoxMCPBridge.canTurnOn(hostHome: home, project: Self.project) == ["browsermcp"])
        #expect(BoxMCPBridge.bridgeable(hostHome: home, project: "/Users/me/code/other") == ["wax"])
        #expect(BoxMCPBridge.bridgeable(hostHome: home) == ["wax"])
    }

    @Test("every folder gets the browser, an empty one too, where it is published")
    func everyFolder() throws {
        let folder = try Self.scratch()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let wanted = BoxAddons.wanted(project: folder, host: .mac)
        #expect(wanted.map(BoxAddons.readyWord) == ["browser"])
        #expect(BoxAddons.memoryMiB(base: nil, addons: wanted) == 4096)
        #expect(BoxBrowser.isWanted(project: folder, host: .mac))
        // Nothing to download on Linux yet: no row that fails at every start.
        #expect(BoxBrowser.isWanted(project: folder, host: .linux) == false)
    }

    // MARK: The window

    @Test("the window can say what a person does there, and nothing else")
    func windowSays() {
        let body = #"[{"do":"take"},{"do":"share","site":"a.com"},{"do":"forget","site":"a.com"},{"do":"way","id":"1"},{"no":1},{"do":"seen","n":3}]"#
        let lines = BoxBrowserWindowRules.lines(Data(body.utf8)).map { String(decoding: $0, as: UTF8.self) }
        #expect(lines.count == 2)
        #expect(lines.first == #"{"do":"take"}"#)
        #expect(BoxBrowserWindowRules.lines(Data("not json".utf8)).isEmpty)
        #expect(BoxBrowserWindowRules.kind(Data(#"{"frame": "x"}"#.utf8)) == "frame")
        #expect(BoxBrowserWindowRules.kind(Data(#"{"keep": {}}"#.utf8)) == nil)
        #expect(BoxBrowserWindowRules.same("", "") == false)
        #expect(BoxBrowserWindowRules.same("ab", nil) == false)
        #expect(BoxBrowserWindowRules.same("ab", "ab"))
    }

    @Test("a request the page would not send is not taken", arguments: [
        "GET / HTTP/1.0", "GET http://x/ HTTP/1.1", "GET /", "POST /say HTTP/1.1\r\nHost: a\r\nHost: b",
        "POST /say HTTP/1.1\r\nTransfer-Encoding: chunked", "POST /say HTTP/1.1\r\nContent-Length: -1",
        "POST /say HTTP/1.1\r\nContent-Length: 99999999", "GET / HTTP/1.1\r\nnonsense",
    ])
    func badRequests(head: String) {
        #expect(BoxBrowserRequest(head: head) == nil)
    }

    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures/box-browser").path

    /// Runs a fixture with python3; its output when it fails.
    private static func python(_ words: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3"] + words
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    @Test("the window opens once for one key, and answers nobody else")
    func windowDoor() throws {
        let heard = Locked<[BoxBrowserWindow.Event]>([])
        let window = try #require(BoxBrowserWindow { event in heard.withLock { $0.append(event) } })
        defer { window.close() }
        window.show(Data(#"{"state": {"driver": "agent", "agent": "claude"}}"#.utf8))
        window.show(Data(#"{"keep": {"site": "a.com", "login": "SECRET"}}"#.utf8))
        let key = try #require(window.address?.fragment())
        let ran = try Self.python(["\(Self.fixtures)/window.py", String(window.port), key])
        #expect(ran.status == 0, "\(ran.output)")
        #expect(heard.value.first == .opened)
        #expect(heard.value.contains(.said(Data(#"{"do":"take"}"#.utf8))))
        #expect(heard.value.count == 2)
        #expect(window.address == nil)
    }

    // MARK: The service

    /// Playwright's or the system's, for the proof below.
    private static let chromium: String? = {
        if let named = ProcessInfo.processInfo.environment["RV_TEST_CHROMIUM"] { return named }
        let root = "/opt/pw-browsers"
        let shells = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).filter { $0.hasPrefix("chromium_headless_shell") }
        return shells.map { "\(root)/\($0)/chrome-headless-shell-linux64/chrome-headless-shell" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    @Test("the service's program and an agent's end of it are valid Python")
    func programs() throws {
        for program in [BoxBrowser.service, BoxBrowser.client] {
            let ran = try Self.python(["-I", "-c", "import sys; compile(sys.argv[1], 'rv', 'exec')", program])
            #expect(ran.status == 0, "\(ran.output)")
        }
        // No argument list may be longer than Linux takes for one word.
        #expect(BoxBrowser.service.utf8.count < 128 * 1024)
    }

    @Test("the promises hold in a real Chromium", .enabled(if: chromium != nil, "needs a Linux Chromium"))
    func proof() throws {
        let folder = try Self.scratch()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try BoxBrowser.service.write(toFile: "\(folder)/service.py", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: "\(folder)/world", withIntermediateDirectories: true)
        let ran = try Self.python(["\(Self.fixtures)/proof.py", "\(folder)/service.py", try #require(Self.chromium), "\(folder)/world"])
        #expect(ran.status == 0, "\(ran.output)")
    }
}
