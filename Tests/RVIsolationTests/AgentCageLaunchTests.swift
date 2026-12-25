import Foundation
import RVDomain
import Testing
@testable import RVIsolation
#if os(Linux)
import Glibc
import RVIsolationCore
#else
import Darwin
#endif

@Suite("The lighter box's launch on the wire")
struct AgentCageLaunchWireTests {
    @Test func theWallIsOnTheWireOnlyWhenAsked() throws {
        func text(_ cage: Bool?) throws -> String {
            let frame = WorkspaceControlRequestFrame(
                id: UUID(), payload: .launchRuntime(.init(executable: "/bin/sh", agentCage: cage)))
            let body = try #require(WorkspaceControlCodec.encodeRequest(frame))
            guard case .frame(let decoded) = WorkspaceControlCodec.decodeRequest(body),
                case .launchRuntime(let fields) = decoded.payload
            else {
                Issue.record("the launch did not decode")
                return ""
            }
            #expect(fields.agentCage == cage)
            return String(decoding: body, as: UTF8.self)
        }
        #expect(try text(true).contains(#""agentCage":true"#))
        #expect(try text(nil).contains("agentCage") == false)
    }

    @Test(arguments: [(Bool?.none, false), (false, false), (true, true)])
    func aLaunchTakesTheWallItNames(field: Bool?, cage: Bool) throws {
        let parsed = LaunchRuntimePayload.parse(
            .init(executable: "/bin/sh", agentCage: field), resourcePolicy: .empty, project: "/proj")
        #expect(try parsed.get().agentCage == cage)
    }

    @Test func twoWallsAreRefused() throws {
        let options = try #require(MicroVMLaunchOptions(image: "alpine:3.20", cpus: 2, memoryMiB: 1024))
        let parsed = LaunchRuntimePayload.parse(
            .init(executable: "/bin/sh", microvm: options, agentCage: true), resourcePolicy: .empty, project: "/proj")
        guard case .failure(.invalidRequest) = parsed else {
            Issue.record("two walls were accepted: \(parsed)")
            return
        }
    }

    @Test func aReusedRuntimeIsNeverOneOfAnotherWall() {
        let parsed = EnsureTerminalRuntimePayload.parse(
            .init(executable: "/bin/sh", agentCage: true, io: "terminal", rows: 24, columns: 80))
        guard case .failure(.invalidRequest) = parsed else {
            Issue.record("ensure must refuse the lighter box: \(parsed)")
            return
        }
    }
}

#if os(macOS) || os(Linux)
@Suite("The lighter box: what a launch needs, and how it ends")
struct AgentCageLaunchTests {
    private static func prepare(
        home: String? = "/tmp/rv-cage-home", profile: RuntimeResourceProfile? = nil, requested: RequestedIsolation = .contained
    ) throws -> Result<IsolatedLaunchRequest, IsolationApplyError> {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let workspace = try #require(WorkingDirectory(validating: folder))
        let plan = try compileIsolationPlan(IsolationCompileRequest(requested: requested, workspace: workspace)).get()
        let command = try #require(IsolatedCommand(executable: "/bin/true"))
        return prepareAgentCage(plan, command, resourceProfile: profile, home: home)
    }

    @Test(.enabled(if: AgentCageStart.isOffered == false, "this rv has the lighter box"))
    func anRVWithoutItRefuses() throws {
        #expect(try Self.prepare() == .failure(.backendUnavailable))
    }

    @Test(.enabled(if: AgentCageStart.isOffered && geteuid() != 0, "this rv has no lighter box, or runs as root"))
    func aLaunchIsOfTheProjectWithAHomeOfItsOwn() throws {
        let request = try Self.prepare().get()
        let folder = try #require(posixRealpath(FileManager.default.temporaryDirectory.path))
        #expect(request.launch == .agentCage(AgentCageProfile(workspacePath: folder)))
        #expect(request.resources?.privateHome == "/tmp/rv-cage-home")
        #expect(try Self.prepare(requested: .observed) == .failure(.profileNotApplicable))
        #expect(try Self.prepare(home: nil).isFailure)
        // It would see the files where they are, so none is shared.
        let shares = RuntimeResourceProfile(
            id: "tools", projects: ["/tmp"], executableLinks: [.init(name: "claude", target: "/usr/bin/claude")])
        #expect(try Self.prepare(profile: shares).isFailure)
    }

    @Test(.enabled(if: AgentCageStart.isOffered && geteuid() == 0, "only for root"))
    func rootIsRefused() throws {
        #expect(try Self.prepare() == .failure(.resourceStagingFailed("the lighter box as root")))
    }

    @Test(arguments: [("abc", true), ("", false), ("ab", false), ("abcabc", false), ("abd", false), ("abc\n", false)])
    func onlyTheHelpersOwnWordSaysNothingIsLeft(rest: String, over: Bool) {
        #expect(AgentCageEnd.saidOver(Data(rest.utf8), nonce: "abc") == over)
    }

    /// `leaves` what the program does with SIGTERM: a deaf one is waited for
    /// until the limit, and left to its caller.
    @Test(arguments: [("exec sleep 30", true), ("trap '' TERM; echo; while :; do sleep 1; done", false)])
    func theHelperIsAskedAndWaitedFor(script: String, leaves: Bool) throws {
        let child = Process()
        let output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "echo; " + script]
        child.standardOutput = output
        // The child gets this thread's blocked signals.
        var term = sigset_t(), before = sigset_t()
        sigemptyset(&term)
        sigaddset(&term, SIGTERM)
        pthread_sigmask(SIG_UNBLOCK, &term, &before)
        defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
        try child.run()
        defer {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
        }
        _ = try output.fileHandleForReading.read(upToCount: leaves ? 1 : 2)
        let clock = ContinuousClock()
        let taken = clock.measure { AgentCageEnd.ask(child.processIdentifier, limit: leaves ? 20 : 0.3) }
        let pid = child.processIdentifier
        #expect((sessionLeaderHasExited(pid) || processIsGone(pid)) == leaves)
        #expect(leaves ? taken < .seconds(10) : taken >= .milliseconds(300))
    }
}
#endif

#if os(Linux)
@Suite("The lighter box's home for one run")
struct AgentCageHomeTests {
    /// With rv's own folder there, as a box's host makes it.
    private static func fixture() throws -> ProjectCopyFixture {
        let fixture = try ProjectCopyFixture()
        try FileManager.default.createDirectory(
            at: fixture.config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return fixture
    }

    @Test func aRunsHomeIsItsOwnAndASweepTakesOnlyItsProjects() throws {
        let fixture = try Self.fixture()
        let made = try (0..<2).map { _ in
            try #require(AgentCageHome.path(configuration: fixture.config, project: fixture.project))
        }
        let other = try #require(AgentCageHome.path(configuration: fixture.config, project: "/somewhere/else"))
        let folder = fixture.config.path + "/cage"
        #expect(made[0] != made[1] && (made + [other]).allSatisfy { $0.hasPrefix(folder + "/") })
        // A program's socket in its $TMPDIR has room for a name.
        #expect(made[0].dropFirst(folder.count).count <= 20)
        #expect(access(made[0], F_OK) != 0)
        var info = stat()
        #expect(stat(folder, &info) == 0 && info.st_mode & 0o777 == 0o700)

        for home in made + [other] { try ProjectCopyFixture.write(home + "/deep/er/file", "x") }
        // Folders an agent closed to itself, as Go's module cache is.
        #expect(chmod(made[0] + "/deep/er", 0o500) == 0 && chmod(made[0] + "/deep", 0) == 0)
        AgentCageHome.sweep(configuration: fixture.config, project: fixture.project)
        #expect(made.allSatisfy { access($0, F_OK) != 0 } && access(other + "/deep/er/file", F_OK) == 0)
        #expect(AgentCageHome.remove(other) && access(other, F_OK) != 0)
        // One that is gone is removed.
        #expect(AgentCageHome.remove(other) && AgentCageHome.remove("/nonexistent/rv/home"))
    }

    @Test func aLinkInItsPlaceIsNotFollowed() throws {
        let fixture = try Self.fixture()
        try fixture.write("mine", "keep")
        let home = try #require(AgentCageHome.path(configuration: fixture.config, project: fixture.project))
        try #require(symlink(fixture.project, home) == 0)
        #expect(AgentCageHome.remove(home) == false)
        #expect(fixture.text("mine") == "keep")
    }
}

@Suite("What the lighter box finds of this computer's tools")
struct AgentCageToolsTests {
    /// A home with tools and secrets in it, and what `find` makes of it.
    private final class Home {
        let fixture: ProjectCopyFixture
        let place: AgentCageTools.Place

        init(_ files: [String]) throws {
            fixture = try ProjectCopyFixture()
            let home = (fixture.project as NSString).deletingLastPathComponent + "/home"
            place = AgentCageTools.Place(
                home: home, project: fixture.project, copy: fixture.config.path + "/boxes/1/copy",
                configuration: home + "/.config/rv")
            for file in files + [".config/rv/config.toml"] {
                try ProjectCopyFixture.write(home + "/" + file, "#!/bin/sh\n", mode: 0o755)
            }
        }

        func link(_ name: String, to target: String) throws {
            let path = place.home + "/" + name
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try #require(symlink(target, path) == 0)
        }

        func find(_ folders: [String] = [], executable: String = "/usr/bin/env") -> AgentCageTools {
            AgentCageTools.find(
                hostPATH: (folders.map { place.home + "/" + $0 } + ["/usr/bin", "/bin"]).joined(separator: ":"),
                executable: executable, place: place)
        }

        func reads(_ tools: AgentCageTools, _ relative: String) -> Bool {
            let path = place.home + "/" + relative
            return tools.readable.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }

    @Test func aToolsFolderIsReadWithoutTheSecretInIt() throws {
        let home = try Home([".cargo/bin/cargo", ".cargo/registry/index", ".cargo/credentials.toml", ".ssh/id_ed25519", "notes.txt"])
        let tools = home.find([".cargo/bin"])
        #expect(tools.path.split(separator: ":").map(String.init).contains(home.place.home + "/.cargo/bin"))
        #expect(home.reads(tools, ".cargo/bin/cargo") && home.reads(tools, ".cargo/registry/index"))
        for secret in [".cargo/credentials.toml", ".cargo", ".ssh/id_ed25519", ".ssh", "notes.txt", "", ".config/rv/config.toml"] {
            #expect(home.reads(tools, secret) == false, "\(secret)")
        }
    }

    @Test func aHomeFullOfToolsIsNeverGrantedWhole() throws {
        let home = try Home([".local/bin/tool", ".local/share/other/data", ".local/state/s"])
        let tools = home.find([".local/bin", "."])
        #expect(home.reads(tools, ".local/bin/tool"))
        #expect(home.reads(tools, ".local/share/other/data") == false && home.reads(tools, ".local/state/s") == false)
        #expect(tools.readable.allSatisfy { home.place.home.hasPrefix($0) == false && $0 != "/" })
    }

    /// `~/.local/bin/claude` is a link into `~/.local/share/claude/versions`.
    @Test func anAgentIsReadWhereItsLinkLeads() throws {
        let home = try Home([".local/share/agent/versions/2/agent", ".local/share/agent/versions/2/lib", ".local/share/mail/box"])
        try home.link(".local/bin/agent", to: home.place.home + "/.local/share/agent/versions/2/agent")
        let tools = home.find([".local/bin"], executable: home.place.home + "/.local/bin/agent")
        #expect(home.reads(tools, ".local/share/agent/versions/2/agent"))
        #expect(home.reads(tools, ".local/share/agent/versions/2/lib"))
        #expect(home.reads(tools, ".local/share/mail/box") == false)
    }

    @Test func aProgramNamedByItsPathBringsItselfAlone() throws {
        let home = try Home(["work/run", "work/private"])
        let tools = home.find(executable: home.place.home + "/work/run")
        #expect(home.reads(tools, "work/run") && home.reads(tools, "work/private") == false)
    }

    /// Someone who may write a tool's folder could else point a name in it
    /// at a secret: the helper opens what a link leads to.
    @Test func aLinkBesideASecretIsNotFollowed() throws {
        let home = try Home([".cargo/bin/cargo", ".cargo/credentials.toml", ".ssh/id_ed25519"])
        try home.link(".cargo/planted", to: home.place.home + "/.ssh")
        #expect(home.find([".cargo/bin"]).readable.contains { $0.contains(".ssh") || $0.hasSuffix("planted") } == false)
    }

    @Test func theProjectsOwnToolsAreTheCopys() throws {
        let home = try Home([])
        let place = home.place
        #expect(AgentCageTools.inBox(place.project + "/node_modules/.bin/x", place) == place.copy + "/node_modules/.bin/x")
        #expect(AgentCageTools.inBox(place.project, place) == place.copy)
        #expect(AgentCageTools.inBox(place.project + "-2/x", place) == place.project + "-2/x")
        try home.link("app", to: place.project)
        #expect(AgentCageTools.inBox(place.home + "/app/x", place) == place.home + "/app/x")
        try home.fixture.write("x", "")
        #expect(AgentCageTools.inBox(place.home + "/app/x", place) == place.copy + "/x")
        let tools = AgentCageTools.find(hostPATH: place.project + "/bin:/usr/bin", executable: "/usr/bin/env", place: place)
        #expect(tools.readable.contains { $0.hasPrefix(place.project) } == false)
    }
}
#endif
