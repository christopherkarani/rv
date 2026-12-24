#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// The box home in the micro-VM: the host stages the same files the cage
/// writes into one launch folder (rv-owned apart from copied user files),
/// world-readable for the guest user, with no login in any of them.
@Suite("Box VM home staging")
struct BoxVMHomeStagingTests {
    static let access = "rvph_" + String(repeating: "a", count: 32)
    static let realAccess = "eyJhbGciOiJSUzI1NiJ9." + "eyJjb2RleCI6InJlYWwifQ" + ".c2ln"
    static let token = String(repeating: "0f", count: 16)

    static func mode(_ path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & 0o7777
    }

    @Test func codexStandInIsOwnedAndUserFilesAreCopied() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".config/rv/logins/codex-account.json", #"{"accountID":"acct_123","planType":"pro"}"#)
        try fixture.put(".codex/AGENTS.md", "be brief\n")
        try fixture.put(".codex/prompts/review.md", "review it\n")
        let stageRoot = fixture.root.appendingPathComponent("vm/projects/abc/home-stage").path
        let plan = try #require(BoxAgentLaunchStaging.stageGuestHome(
            agent: .codex,
            lease: [("RV_CODEX_ACCESS_TOKEN", Self.access), ("RV_CODEX_BASE_URL", "http://127.0.0.1:41001/s/X")],
            stageRoot: stageRoot, token: Self.token, workspace: fixture.root.path, projectPathInBox: "/Users/ada/app",
            hostHome: fixture.host))
        let folder = "\(stageRoot)/\(Self.token)"
        let auth = try String(contentsOfFile: "\(folder)/owned/.codex/auth.json", encoding: .utf8)
        #expect(auth.contains(Self.access))
        #expect(FileManager.default.fileExists(atPath: "\(folder)/owned/.gitconfig"))
        #expect(FileManager.default.fileExists(atPath: "\(folder)/owned/.codex/config.toml"))
        #expect(FileManager.default.fileExists(atPath: "\(folder)/copied/.codex/AGENTS.md"))
        #expect(FileManager.default.fileExists(atPath: "\(folder)/copied/.codex/prompts/review.md"))
        #expect(FileManager.default.fileExists(atPath: "\(folder)/owned/.codex/AGENTS.md") == false)
        // Every planned file is staged, each under the folder its rule names.
        for file in plan.home.files {
            let kind = file.rvOwned ? "owned" : "copied"
            #expect(FileManager.default.contents(atPath: "\(folder)/\(kind)/\(file.path)") == file.contents, "\(file.path)")
        }
        // The guest user reads them; the project's VM folder keeps them private.
        #expect(Self.mode("\(folder)/owned/.codex/auth.json") == 0o644)
        #expect(Self.mode("\(folder)/owned/.codex") == 0o755)
        #expect(Self.mode(stageRoot) == 0o755)
        #expect(Self.mode((stageRoot as NSString).deletingLastPathComponent) == 0o700)
    }

    @Test func aRealValueUnderALoginNameIsNeverStaged() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".config/rv/logins/codex-account.json", #"{"accountID":"acct_123"}"#)
        let stageRoot = fixture.root.appendingPathComponent("stage").path
        let plan = try #require(BoxAgentLaunchStaging.stageGuestHome(
            agent: .codex,
            lease: [("RV_CODEX_ACCESS_TOKEN", Self.realAccess), ("RV_CODEX_BASE_URL", "http://127.0.0.1:1/s/X")],
            stageRoot: stageRoot, token: Self.token, workspace: fixture.root.path, projectPathInBox: nil,
            hostHome: fixture.host))
        #expect(plan.home.file(".codex/auth.json") == nil)
        let walker = FileManager.default.enumerator(atPath: stageRoot)
        while let relative = walker?.nextObject() as? String {
            guard let data = FileManager.default.contents(atPath: "\(stageRoot)/\(relative)") else { continue }
            #expect(SecretPatternRules.contains(Array(Self.realAccess.utf8), in: Array(data)) == false, "\(relative)")
        }
    }

    @Test func aTakenOrInvalidLaunchFolderStagesNothing() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        let stageRoot = fixture.root.appendingPathComponent("stage").path
        let lease = [("CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat01-" + Self.access)]
        func stage(_ token: String) -> BoxAgentLaunchPlan? {
            BoxAgentLaunchStaging.stageGuestHome(
                agent: .claude, lease: lease, stageRoot: stageRoot, token: token, workspace: fixture.root.path,
                projectPathInBox: nil, hostHome: fixture.host)
        }
        #expect(stage("../escape") == nil)
        #expect(stage("ABCDEF0123456789") == nil)
        #expect(stage(Self.token) != nil)
        // Another launch's folder is never reused or removed.
        let marker = "\(stageRoot)/\(Self.token)/owned/.gitconfig"
        #expect(stage(Self.token) == nil)
        #expect(FileManager.default.fileExists(atPath: marker))
        // A linked stage root is refused.
        let linked = fixture.root.appendingPathComponent("linked").path
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: fixture.host)
        #expect(BoxAgentLaunchStaging.stageGuestHome(
            agent: .claude, lease: lease, stageRoot: linked, token: Self.token, workspace: fixture.root.path,
            projectPathInBox: nil, hostHome: fixture.host) == nil)
        #expect(FileManager.default.fileExists(atPath: "\(fixture.host)/\(Self.token)") == false)
    }

    /// A box stopped before its disks were flushed left homes with copied
    /// skills, rv's manifest and OpenCode's service.json as zero bytes;
    /// OpenCode then refused every later start. The repair takes those
    /// out (so the copy writes them again) and nothing the agent wrote.
    @Test(.enabled(if: hasPython, "needs python3 and a user that is not root"))
    func repairDropsZeroFilledCopiesAndLeavesTheAgentsFiles() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("rv-home-repair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        // The script leaves alone anything reached through a link, and
        // macOS's /var is one: the real path, as pwd -P gives it.
        let real = try #require(realpath(made.path, nil))
        let root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        free(real)
        let stage = root.appendingPathComponent("stage")
        let home = root.appendingPathComponent("home")
        let outside = root.appendingPathComponent("outside")
        func put(_ base: URL, _ path: String, _ data: Data) throws {
            let file = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let zeros = Data(repeating: 0, count: 64)
        let skill = Data("# rv skill\n".utf8)
        for path in ["copied/skills/rv/SKILL.md", "copied/notes.md", "copied/empty.md", "copied/link/x.md", "copied/blank.md"] {
            try put(stage, path, path.hasSuffix("empty.md") ? Data() : skill)
        }
        try put(home, "skills/rv/SKILL.md", zeros)
        try put(home, "notes.md", Data("the agent's own\n".utf8))
        try put(home, "empty.md", Data())
        try put(home, "blank.md", Data())
        try put(home, "mine.bin", zeros)
        try put(home, ".cache/rv/home-manifest", zeros)
        try put(home, ".config/opencode/service.json", zeros)
        try put(outside, "x.md", zeros)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("link"), withDestinationURL: outside)

        #expect(try Self.python(BoxHomeStage.repairScript, stage.path, home.path, BoxHomeStage.codexStandInSignature) == 0)

        func exists(_ base: URL, _ path: String) -> Bool {
            FileManager.default.fileExists(atPath: base.appendingPathComponent(path).path)
        }
        #expect(exists(home, "skills/rv/SKILL.md") == false)
        #expect(exists(home, "blank.md") == false)
        #expect(exists(home, ".cache/rv/home-manifest") == false)
        #expect(exists(home, ".config/opencode/service.json") == false)
        #expect(exists(home, "notes.md"))
        #expect(exists(home, "empty.md"))
        #expect(exists(home, "mine.bin"))
        #expect(exists(outside, "x.md"))
        let token = String(repeating: "a", count: 32)
        #expect(BoxHomeStage.repairArguments(token: token, home: "/home/rv")?.suffix(3)
            == ["\(BoxHomeStage.guestDirectory)/\(token)", "/home/rv", BoxHomeStage.codexStandInSignature])
        #expect(BoxHomeStage.repairArguments(token: "short", home: "/home/rv") == nil)
    }

    /// rv's stand-in Codex login from an earlier launch goes when this
    /// launch stages none; a login Codex made itself, or one this launch
    /// stages, stays (20 Dec: a refused sign-in made Codex send the stale
    /// stand-in to ChatGPT and say "log out and sign in again").
    @Test(.enabled(if: hasPython, "needs python3 and a user that is not root"))
    func repairDropsAStaleCodexStandInOnly() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("rv-home-repair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        let real = try #require(realpath(made.path, nil))
        let root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        free(real)
        let standIn = Data(#"{"tokens":{"access_token":"e30.e30.\#(CodexChatGPTLogin.placeholderSignature)"}}"#.utf8)
        func run(staged: Bool, home contents: Data) throws -> Bool {
            let stage = root.appendingPathComponent("stage-\(UUID().uuidString)")
            let home = root.appendingPathComponent("home-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
            try contents.write(to: home.appendingPathComponent(".codex/auth.json"))
            try FileManager.default.createDirectory(at: stage.appendingPathComponent("owned/.codex"), withIntermediateDirectories: true)
            if staged { try standIn.write(to: stage.appendingPathComponent("owned/.codex/auth.json")) }
            #expect(try Self.python(BoxHomeStage.repairScript, stage.path, home.path, BoxHomeStage.codexStandInSignature) == 0)
            return FileManager.default.fileExists(atPath: home.appendingPathComponent(".codex/auth.json").path)
        }
        #expect(try run(staged: false, home: standIn) == false)
        #expect(try run(staged: true, home: standIn))
        #expect(try run(staged: false, home: Data(#"{"tokens":{"access_token":"eyJreal.body.sig"}}"#.utf8)))
    }

    @Test func tokensAndPathsTheGuestCopyReads() {
        #expect(BoxHomeStage.isToken(BoxHomeStage.newToken()))
        #expect(BoxHomeStage.newToken() != BoxHomeStage.newToken())
        #expect(!BoxHomeStage.isToken("short"))
        #expect(!BoxHomeStage.isToken(String(repeating: "g", count: 32)))
        #expect(BoxHomeStage.isStageablePath(".claude/agents/a b.md"))
        #expect(!BoxHomeStage.isStageablePath(".claude/agents/a\nb.md"))
        #expect(!BoxHomeStage.isStageablePath(".claude/../x"))
        #expect(!BoxHomeStage.isStageablePath("/etc/passwd"))
        #expect(BoxHomeStage.guestArguments(token: Self.token, home: "/home/rv")
            == ["/usr/bin/python3", "-I", "-c", BoxHomeStage.copyScript, "/run/rv/home-stage/\(Self.token)", "/home/rv"])
        #expect(BoxHomeStage.guestArguments(token: "../x", home: "/home/rv") == nil)
    }

    /// The image build's scratch folders go only when root owns them and
    /// they are not links; here, as a user, both kinds stay.
    @Test(.enabled(if: hasPython, "needs python3 and a user that is not root"))
    func scratchFoldersGoOnlyWhenRootOwnsThem() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("rv-scratch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let mine = base.appendingPathComponent("opencode")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: mine.appendingPathComponent("kept"))
        try FileManager.default.createSymbolicLink(
            at: base.appendingPathComponent("node-compile-cache"), withDestinationURL: mine)
        #expect(try Self.python(BoxHomeStage.scratchScript, base.path, "opencode", "node-compile-cache", "absent") == 0)
        #expect(FileManager.default.fileExists(atPath: mine.appendingPathComponent("kept").path))
        #expect(BoxHomeStage.scratchArguments.suffix(3) == ["/tmp", "opencode", "node-compile-cache"])
    }

    /// Runs one of the guest's Python scripts here with `arguments`.
    static func python(_ script: String, _ arguments: String...) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-c", script] + arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    static let hasPython = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")
        && getuid() != 0

    /// What `rv-box-init --home` did, in one process (23 Dec 2026: the
    /// shell copy took 33 s of a box start). Owned files are replaced;
    /// copied ones follow the Mac only while the agent left them as rv
    /// copied them; nothing goes through a link in the home.
    @Test(.enabled(if: hasPython, "needs python3 and a user that is not root"))
    func theGuestCopyKeepsWhatTheAgentChanged() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("rv-home-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        // The script refuses a home behind a link, and macOS's /var is one.
        let real = try #require(realpath(made.path, nil))
        let root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        free(real)
        let stage = root.appendingPathComponent("stage"), home = root.appendingPathComponent("home")
        let outside = root.appendingPathComponent("outside")
        for folder in [home, outside] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        func put(_ base: URL, _ path: String, _ text: String) throws {
            let url = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func read(_ path: String) -> String? {
            (try? Data(contentsOf: home.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
        }
        try put(stage, "copied/.claude/settings.json", "v1")
        try put(stage, "copied/.claude/agents/a.md", "a1")
        try put(stage, "copied/.claude/kept.md", "mac")
        try put(stage, "owned/.codex/auth.json", "o1")
        try put(stage, "copied/linked/x.md", "l1")
        try put(home, ".claude/kept.md", "the agent's")
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("linked"), withDestinationURL: outside)
        #expect(try Self.python(BoxHomeStage.copyScript, stage.path, home.path) == 0)
        #expect(read(".claude/settings.json") == "v1" && read(".claude/agents/a.md") == "a1")
        #expect(read(".claude/kept.md") == "the agent's")
        #expect(read(".codex/auth.json") == "o1")
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("x.md").path) == false)
        let mode = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(".claude/settings.json").path)
        #expect((mode[.posixPermissions] as? Int) == 0o600)

        try put(stage, "copied/.claude/settings.json", "v2")
        try put(stage, "copied/.claude/agents/a.md", "a2")
        try put(stage, "owned/.codex/auth.json", "o2")
        try put(home, ".claude/agents/a.md", "edited in the box")
        #expect(try Self.python(BoxHomeStage.copyScript, stage.path, home.path) == 0)
        #expect(read(".claude/settings.json") == "v2")
        #expect(read(".claude/agents/a.md") == "edited in the box")
        #expect(read(".codex/auth.json") == "o2")
        let manifest = read(".cache/rv/home-manifest") ?? ""
        #expect(manifest.contains("\t.claude/settings.json\n") && manifest.contains("\t.claude/agents/a.md\n"))
        #expect(manifest.contains("kept.md") == false)
        // A copied file the agent closed is the agent's, and stops nothing else.
        let closed = home.appendingPathComponent(".claude/agents/a.md")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        try put(stage, "copied/.claude/settings.json", "v3")
        #expect(try Self.python(BoxHomeStage.copyScript, stage.path, home.path) == 0)
        #expect(read(".claude/settings.json") == "v3")
        // A relative home, or a home through a link, is refused.
        #expect(try Self.python(BoxHomeStage.copyScript, stage.path, "home") != 0)
        #expect(try Self.python(BoxHomeStage.copyScript, stage.path, home.appendingPathComponent("linked").path) != 0)
    }
}
