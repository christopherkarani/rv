#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation

/// A Mac home stand-in and an empty box home, both temporary.
struct BoxHomeFixture {
    let root: URL
    var host: String { root.appendingPathComponent("host").path }
    var box: String { root.appendingPathComponent("box").path }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-boxhome-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root.appendingPathComponent("host").path, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root.appendingPathComponent("box").path, withIntermediateDirectories: true)
    }

    func put(_ relative: String, _ text: String) throws {
        let url = URL(fileURLWithPath: host).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func link(_ relative: String, to target: String) throws {
        let url = URL(fileURLWithPath: host).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    /// Every regular file under the box home, home-relative, with its bytes.
    func boxFiles() -> [String: Data] {
        var found: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(atPath: box)
        while let relative = enumerator?.nextObject() as? String {
            let path = "\(box)/\(relative)"
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            found[relative] = FileManager.default.contents(atPath: path)
        }
        return found
    }

    func tearDown() { try? FileManager.default.removeItem(at: root) }
}

@Suite("BoxHomeStaging")
struct BoxHomeStagingTests {
    @Test func claudeArrivesWithSettingsMemorySkillsAndMCP() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".claude/settings.json", """
            {"model":"opus","apiKeyHelper":"~/bin/key.sh","permissions":{"allow":["Bash(ls)"]},
             "env":{"DISABLE_TELEMETRY":"1","ANTHROPIC_BASE_URL":"https://corp.example","MY_SERVICE_TOKEN":"abc"}}
            """)
        try fixture.put(".claude/CLAUDE.md", "Use tabs.\n")
        try fixture.put(".claude/skills/review/SKILL.md", "# Review\n")
        try fixture.put(".claude/commands/ship.md", "ship it\n")
        try fixture.put(".claude.json", """
            {"oauthAccount":{"emailAddress":"ada@example.com"},"userID":"u1","projects":{"/x":{}},
             "mcpServers":{"linear":{"command":"npx","args":["-y","linear-mcp"],"env":{"LINEAR_API_KEY":"lin_api_x","LOG":"debug",
               "GH_TOKEN":"${GH_TOKEN}"}}}}
            """)
        try fixture.put(".claude/projects/-x/session.jsonl", "{\"history\":1}\n")
        try fixture.put(".claude/.credentials.json", "{}")

        let plan = BoxHomeStaging.plan(
            agent: .claude, source: BoxHomeStaging.liveSource(hostHome: fixture.host), identity: (name: "Ada", email: nil))
        let settings = try #require(plan.file(".claude/settings.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: settings.contents) as? [String: Any])
        #expect(object["model"] as? String == "opus")
        #expect(object["apiKeyHelper"] == nil)
        #expect(object["permissions"] != nil)
        #expect((object["env"] as? [String: String]) == ["DISABLE_TELEMETRY": "1"])
        #expect(plan.file(".claude/CLAUDE.md")?.contents == Data("Use tabs.\n".utf8))
        #expect(plan.file(".claude/skills/review/SKILL.md") != nil)
        #expect(plan.file(".claude/commands/ship.md") != nil)
        let mcp = try #require(plan.file(".claude.json"))
        let mcpObject = try #require(try JSONSerialization.jsonObject(with: mcp.contents) as? [String: Any])
        #expect(Set(mcpObject.keys) == ["mcpServers"], "account and project state stay home")
        let linear = try #require((mcpObject["mcpServers"] as? [String: Any])?["linear"] as? [String: Any])
        #expect((linear["env"] as? [String: String]) == ["LOG": "debug", "GH_TOKEN": "${GH_TOKEN}"])
        #expect(plan.maskedEntries == 4)
        #expect(plan.files.contains { $0.path.hasPrefix(".claude/projects") } == false)
        #expect(plan.file(".claude/.credentials.json") == nil)
        #expect(String(decoding: try #require(plan.file(".gitconfig")).contents, as: UTF8.self).contains("name = Ada"))
        #expect(plan.files.allSatisfy { $0.rvOwned == false || $0.path == ".gitconfig" })
    }

    @Test func aFileHoldingASecretIsLeftOutAndNamed() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".claude/skills/deploy/SKILL.md", "token: ghp_R8vK2mQ7xT4nL9pW3zH6bJ1cY5sD0fG2aE7u\n")
        try fixture.put(".claude/skills/ok/SKILL.md", "fine\n")
        let plan = BoxHomeStaging.plan(
            agent: .claude, source: BoxHomeStaging.liveSource(hostHome: fixture.host), identity: (nil, nil))
        #expect(plan.file(".claude/skills/deploy/SKILL.md") == nil)
        #expect(plan.leftOut.contains { $0.path == ".claude/skills/deploy/SKILL.md" && $0.reason.contains("github-token") })
        #expect(plan.file(".claude/skills/ok/SKILL.md") != nil)
    }

    @Test func linksNeverPullOutsideFilesIn() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".ssh/id_ed25519", "-----BEGIN OPENSSH PRIVATE KEY-----\n")
        try fixture.link(".claude/skills/key.md", to: "\(fixture.host)/.ssh/id_ed25519")
        try fixture.link(".claude/CLAUDE.md", to: "\(fixture.host)/.ssh/id_ed25519")
        try fixture.put("elsewhere/agents/a.md", "outside\n")
        try fixture.link(".claude/agents", to: "\(fixture.host)/elsewhere/agents")
        let plan = BoxHomeStaging.plan(
            agent: .claude, source: BoxHomeStaging.liveSource(hostHome: fixture.host), identity: (nil, nil))
        #expect(plan.files.map(\.path) == [".gitconfig"])
    }

    /// 20 Dec 2026: Chris's 338 skills (175 of them links into
    /// `~/.agents/skills`, one of 13,902 files) never reached the box: the
    /// whole folder was over 512 files. Each skill now stands alone.
    @Test func skillsComeOneAtATimeLinksIncludedAndAHugeOneStaysAlone() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".claude/skills/review/SKILL.md", "# Review\n")
        try fixture.put(".claude/skills/review/.git/HEAD", "ref: main\n")
        try fixture.put(".claude/skills/review/node_modules/x/index.js", "x\n")
        try fixture.put(".agents/skills/tdd/SKILL.md", "# TDD\n")
        try fixture.put(".agents/skills/tdd/refs/one.md", "one\n")
        try fixture.link(".claude/skills/tdd", to: "\(fixture.host)/.agents/skills/tdd")
        try fixture.put(".claude/skills/huge/SKILL.md", "# Huge\n")
        for index in 0...BoxSkillStaging.maximumSkillFiles {
            try fixture.put(".claude/skills/huge/part\(index).md", "x\n")
        }
        // A skill whose SKILL.md lives in the huge one stays with it; a
        // folder with no SKILL.md is not a skill.
        try fixture.put(".claude/skills/ship/notes.md", "n\n")
        try fixture.link(".claude/skills/ship/SKILL.md", to: "\(fixture.host)/.claude/skills/huge/part1.md")
        try fixture.put(".claude/skills/synced/a/SKILL.md", "# nested\n")
        // Links that must never pull anything in: rv's never-places, a
        // folder outside the home, the home itself, a file.
        try fixture.put(".ssh/config", "Host x\n")
        try fixture.link(".claude/skills/ssh", to: "\(fixture.host)/.ssh")
        try fixture.put(".config/rv/secrets.json", "{}\n")
        try fixture.link(".claude/skills/rvconfig", to: "\(fixture.host)/.config")
        try fixture.link(".claude/skills/home", to: fixture.host)
        try fixture.link(".claude/skills/outside", to: fixture.root.path)
        let plan = BoxHomeStaging.plan(
            agent: .claude, source: BoxHomeStaging.liveSource(hostHome: fixture.host), identity: (nil, nil))
        let skills = plan.files.map(\.path).filter { $0.hasPrefix(".claude/skills/") }.sorted()
        #expect(skills == [
            ".claude/skills/review/SKILL.md", ".claude/skills/tdd/SKILL.md", ".claude/skills/tdd/refs/one.md",
        ])
        #expect(plan.leftOut.contains { $0.path == ".claude/skills/huge" && $0.reason.contains("too large") })
        #expect(plan.leftOut.contains { $0.path == ".claude/skills/ship" && $0.reason.contains("belongs to") })
        #expect(BoxSkillStaging.tooLarge(.claude, hostHome: fixture.host) == [.init(name: "huge", users: 1)])
    }

    @Test func codexAndAgyGetTheirRouting() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".codex/config.toml", "model = \"gpt-5\"\nmodel_provider = \"azure\"\n[mcp_servers.x]\ncommand = \"x\"\napi_key = \"literal-value\"\n")
        try fixture.put(".codex/AGENTS.md", "Be brief.\n")
        try fixture.put(".codex/auth.json", "{\"tokens\":{}}")
        let source = BoxHomeStaging.liveSource(hostHome: fixture.host)
        let stage = BoxLoginStage(agent: .codex, placeholder: "sk-rvph_" + String(repeating: "1", count: 32),
                                  baseURL: "http://127.0.0.1:4300/s/OPENAI_API_KEY")
        let plan = BoxHomeStaging.plan(agent: .codex, source: source, identity: (nil, nil), login: stage)
        let config = String(decoding: try #require(plan.file(".codex/config.toml")).contents, as: UTF8.self)
        #expect(config.hasPrefix("# Set by rv"))
        #expect(config.contains("model = \"gpt-5\""))
        #expect(config.contains("azure") == false)
        #expect(config.contains("literal-value") == false)
        #expect(config.contains("base_url = \"http://127.0.0.1:4300/s/OPENAI_API_KEY\""))
        #expect(plan.file(".codex/config.toml")?.rvOwned == true)
        #expect(plan.file(".codex/AGENTS.md") != nil)
        #expect(plan.file(".codex/auth.json") == nil)

        let agy = BoxHomeStaging.plan(
            agent: .agy, source: source, identity: (nil, nil),
            login: BoxLoginStage(agent: .agy, placeholder: "p", baseURL: "u"))
        #expect(agy.file(".gemini/antigravity-cli/settings.json") != nil)
    }

    @Test func writeKeepsWhatTheAgentChangedInsideAndRefreshesRouting() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try FileManager.default.createDirectory(atPath: "\(fixture.box)/.claude", withIntermediateDirectories: true)
        try Data("edited in the box\n".utf8).write(to: URL(fileURLWithPath: "\(fixture.box)/.claude/CLAUDE.md"))
        try Data("old\n".utf8).write(to: URL(fileURLWithPath: "\(fixture.box)/.gitconfig"))
        var plan = BoxHomeStagingPlan()
        plan.files = [
            BoxHomeFile(path: ".claude/CLAUDE.md", contents: Data("from the Mac\n".utf8), rvOwned: false),
            BoxHomeFile(path: ".claude/skills/a/SKILL.md", contents: Data("skill\n".utf8), rvOwned: false),
            BoxHomeFile(path: ".gitconfig", contents: Data("new\n".utf8)),
            BoxHomeFile(path: "../escape", contents: Data("x".utf8)),
        ]
        let written = BoxHomeStaging.write(plan, toHome: fixture.box)
        #expect(Set(written) == [".claude/skills/a/SKILL.md", ".gitconfig"])
        let files = fixture.boxFiles()
        #expect(files[".claude/CLAUDE.md"] == Data("edited in the box\n".utf8))
        #expect(files[".gitconfig"] == Data("new\n".utf8))
        #expect(FileManager.default.fileExists(atPath: "\(fixture.root.path)/escape") == false)
        var info = stat()
        #expect(lstat("\(fixture.box)/.claude/skills/a/SKILL.md", &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(lstat("\(fixture.box)/.claude/skills", &info) == 0 && info.st_mode & 0o777 == 0o700)
    }
}

@Suite("Box home: Mac-only hooks and MCP servers stay on the Mac")
struct BoxHomeMacOnlyTests {
    @Test func macOnlyHooksStatusLineAndServersAreLeftOutAndTheRestStays() throws {
        let settings = """
            {"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"~/.claude/hooks/herdr-agent-state.sh"}]}],
            "PostToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"jq . >/dev/null"},
            {"type":"command","command":"osascript -e 'display notification \\"done\\"'"}]}]},
            "statusLine":{"type":"command","command":"/Users/me/.claude/statusline.sh"},"model":"opus"}
            """
        let (data, dropped) = try #require(BoxHomeStaging.apply(.claudeSettings, to: Data(settings.utf8)))
        #expect(dropped == 3)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try #require(object["hooks"] as? [String: Any])
        #expect(hooks["SessionStart"] == nil)
        let post = try #require(hooks["PostToolUse"] as? [[String: Any]])
        #expect((post.first?["hooks"] as? [[String: Any]])?.count == 1)
        #expect(object["statusLine"] == nil)
        #expect(object["model"] as? String == "opus")

        let mcp = """
            {"mcpServers":{"wax":{"command":"/Users/me/.local/bin/wax-mcp"},"web":{"command":"npx","args":["-y","x"]}}}
            """
        let (servers, removed) = try #require(BoxHomeStaging.apply(.claudeMCP, to: Data(mcp.utf8)))
        #expect(removed == 1)
        let kept = try #require((try JSONSerialization.jsonObject(with: servers) as? [String: Any])?["mcpServers"] as? [String: Any])
        #expect(Set(kept.keys) == ["web"])
    }

    /// Pi's `wax` at `http://127.0.0.1:3000/mcp` failed in the box with
    /// "fetch failed": the VM's loopback is not the Mac's.
    @Test func aServerOnTheMacsLoopbackIsMacOnlyAndARealURLStays() throws {
        for url in ["http://127.0.0.1:3000/mcp", "http://localhost:8080", "http://[::1]:9/x", "https://127.0.0.2/mcp"] {
            #expect(MacOnlyCommand.loopbackURL(url), "\(url)")
        }
        for url in ["https://mcp.example.com/mcp", "http://10.0.0.5:3000", "file:///tmp/x", "not a url"] {
            #expect(MacOnlyCommand.loopbackURL(url) == false, "\(url)")
        }
        let mcp = """
            {"mcpServers":{"wax":{"url":"http://127.0.0.1:3000/mcp"},"docs":{"url":"https://mcp.example.com/mcp"}}}
            """
        let (servers, removed) = try #require(BoxHomeStaging.apply(.claudeMCP, to: Data(mcp.utf8)))
        #expect(removed == 1)
        let kept = try #require((try JSONSerialization.jsonObject(with: servers) as? [String: Any])?["mcpServers"] as? [String: Any])
        #expect(Set(kept.keys) == ["docs"])
        let claude = try #require(try JSONSerialization.jsonObject(with: Data(mcp.utf8)) as? [String: Any])
        #expect(BoxMCPBridge.servers(claude: claude).macOnly == ["wax"])

        let codex = "[mcp_servers.wax]\nurl = \"http://localhost:3000/mcp\"\n\n[mcp_servers.docs]\nurl = \"https://mcp.example.com\"\n"
        #expect(CodexMCPTables.macOnly(codex) == ["wax"])
        #expect(BoxOpenCodeHome.isMacOnly(["type": "remote", "url": "http://127.0.0.1:3000/mcp"]))
        #expect(BoxOpenCodeHome.isMacOnly(["type": "remote", "url": "https://mcp.example.com"]) == false)
    }
}
