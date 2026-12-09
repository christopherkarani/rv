#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation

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
            == ["/usr/local/sbin/rv-box-init", "--home", "/run/rv/home-stage/\(Self.token)", "/home/rv"])
        #expect(BoxHomeStage.guestArguments(token: "../x", home: "/home/rv") == nil)
    }
}
