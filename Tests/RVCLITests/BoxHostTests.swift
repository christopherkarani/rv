import Foundation
import RVDomain
import RVIsolation
import RVPresentation
import RVSecrets
import Testing

@testable import RVCLI

/// `rv box` on a Linux machine: the VM, and nothing weaker unless its owner
/// says so (`BoxLighterTests`).
@Suite("rv box on Linux")
struct BoxHostTests {
    private static let home = "/home/chris"
    private static let app = "/home/chris/code/app"

    private static func surroundings(
        in directory: String = app, policy: RuntimeResourcePolicy = .empty, secrets: SecretsConfiguration = .empty
    ) -> BoxSurroundings {
        BoxSurroundings(
            host: .linux, workingDirectory: directory, home: home, policy: policy, secrets: secrets,
            hasGitEntry: { $0 == app },
            // A program of this machine never runs in the VM.
            findOnPath: { BoxPathHit(path: "/usr/bin/" + $0, resolved: "/usr/bin/" + $0) })
    }

    private static func start(
        _ words: [String], linux: Bool = false, mac: Bool = false, profile: String? = nil,
        _ surroundings: BoxSurroundings = surroundings()
    ) -> Result<BoxStart, BoxRefusal> {
        BoxPlan.start(linux: linux, mac: mac, profile: profile, captured: words, surroundings: surroundings)
    }

    @Test("every box is the VM, with or without --linux", arguments: [false, true])
    func wall(linux: Bool) throws {
        let launch = try BoxPlanTests.launch(Self.start(["--", "npm", "test"], linux: linux))
        #expect(launch.wall == .linux)
        #expect((launch.project, launch.executable) == (Self.app, "/usr/bin/env"))
        #expect(launch.arguments == ["npm", "test"])
        #expect(launch.shownName == "npm")
    }

    @Test("rv box alone opens a shell in the VM, also with --linux", arguments: [false, true])
    func shell(linux: Bool) throws {
        let launch = try BoxPlanTests.launch(Self.start([], linux: linux, Self.surroundings(in: Self.app + "/src")))
        #expect((launch.wall, launch.project, launch.shownName) == (.linux, Self.app, "bash"))
        #expect(launch.agentName == nil)
    }

    @Test("a Mac box is refused, whatever it would run", arguments: [[], ["claude"], ["--", "true"]])
    func macBox(words: [String]) throws {
        let refusal = try BoxPlanTests.refusal(Self.start(words, mac: true))
        #expect(refusal == BoxHost.macBoxNeedsAMac)
        #expect(refusal.exitCode == 64)
    }

    @Test("a Mac still takes the cage, and --linux on its own still needs a command")
    func macUnchanged() throws {
        #expect(try BoxPlanTests.launch(BoxPlanTests.start(["--", "npm", "test"])).wall == .cage)
        #expect(BoxPlanTests.start([]) == .success(.shell(project: BoxPlanTests.app)))
        #expect(throws: Never.self) { try BoxPlanTests.refusal(BoxPlanTests.start(linux: true, [])) }
    }

    @Test("without keys the start says so, and names no command that would not help")
    func keys() throws {
        let launch = try BoxPlanTests.launch(Self.start(["--", "true"]))
        #expect(launch.keys == .none(next: nil))
        #expect(BoxPlan.headerLine(launch, home: Self.home) == "◆ rv · box for ~/code/app\n")
        #expect(BoxPlan.launchedLines(launch, seconds: 1.2, home: Self.home, workingDirectory: Self.app) == """
              ✓ sealed    writes land when the box ends · rv undo takes them back
              ◐ keys      none staged
              ✓ network   public HTTPS through rv · no network card
              ready in 1.2 s

            """)
    }

    @Test("a profile that shares host files is refused with a step that works here")
    func hostFiles() throws {
        let policy = RuntimeResourcePolicy(profiles: [
            RuntimeResourceProfile(
                id: "claude", projects: [Self.app],
                executableLinks: [.init(name: "claude", target: "/usr/bin/claude")]),
        ])
        let refusal = try BoxPlanTests.refusal(
            Self.start(["--", "true"], profile: "claude", Self.surroundings(policy: policy)))
        #expect(refusal.fix == "name a profile that holds only secrets, or none")
        // Not named, it is passed over.
        #expect(try BoxPlanTests.launch(Self.start(["--", "true"], Self.surroundings(policy: policy))).profile == nil)
    }

    @Test("a machine that can't run the VM says why and what to do")
    func noBoxHere() {
        #expect(BoxPlan.noBoxHere(BoxAgentPreflightResult(
            microVM: false, line: "", reason: "this machine has no KVM", fix: "turn it on")).text
            == "✕ No box can start here: this machine has no KVM.\n  > turn it on\n")
        #expect(BoxPlan.noBoxHere(BoxAgentPreflightResult(microVM: false, line: "", reason: "it is old")).fix
            == "rv doctor")
    }

    @Test("the help names only what works on the system it is read on")
    func help() {
        let linux = HelpText.words(BoxHelp.box(linux: true))
        for word in ["--mac", "--linux", "setup mac", "Mac", "cage", "Seatbelt", "Touch ID", "Apple"] {
            #expect(linux.contains(word) == false, "\(word)")
        }
        #expect(linux.contains("KVM") && linux.contains("rv box [--lighter]"))
        let mac = HelpText.words(BoxHelp.box(linux: false))
        #expect(mac.contains("--mac") && mac.contains("Seatbelt") && mac.contains("rv box setup mac"))
        #expect(mac.contains("--lighter") == false)
    }

    @Test("rv's words name the machine they are read on")
    func words() {
        #expect(BoxImageWords.fact(agent: "claude", seconds: 20, host: .linux)
            == "while you wait · Your real keys stay on this machine; Claude gets stand-ins.")
        #expect(BoxPlan.refusal(.helperMissing(.linux), host: .linux).why == "Boxes need rv-microvm next to rv.")
        #expect(BoxImageProgress().refusal(.disk, again: "rv box", host: .linux).why.hasPrefix("This machine's disk is full"))
        #expect(BoxWall.linux.microVM(on: .linux)?.image == BoxAgentImage.current.reference)
    }

    @Test("only a Mac's start waits for a window")
    func slowStart() {
        #expect(BoxImageAgain.slowLaunchRow("micro-VM", on: .mac) != nil)
        #expect(BoxImageAgain.slowLaunchRow("micro-VM", on: .linux) == nil)
    }

    @Test("the step that stopped a box names the wall it had")
    func stopped() {
        #expect(BoxEndRender.stoppedBoxStep(memoryMiB: nil, host: .mac) == "Stopped   cage, helper, box disk")
        #expect(BoxEndRender.stoppedBoxStep(memoryMiB: nil, host: .linux) == "Stopped   micro-VM, helper, box disk")
        #expect(BoxEndRender.stoppedBoxStep(memoryMiB: 2048, host: .mac).hasPrefix("Stopped   micro-VM, helper, box disk · "))
    }
}

private enum HelpText {
    static func words(_ model: HelpViewModel) -> String {
        (model.sections.flatMap(\.rows).flatMap { [$0.name, $0.description] } + model.examples).joined(separator: "\n")
    }
}

/// What `rv box list` says runs in a box.
@Suite("The rows of a box")
struct BoxRunningTests {
    private static let now = Date(timeIntervalSince1970: 1_000)

    private static func note(_ agent: String, tty: String? = "pts/4") -> BoxRunNote {
        BoxRunNote(project: "/p", agent: agent, pid: 1, tty: tty, startedAt: now.addingTimeInterval(-60))
    }

    private static func seat(_ agent: String, detached: Bool = false) -> BoxSeatRoster.Seat {
        BoxSeatRoster.Seat(agent: agent, ordinal: 0, branch: nil, detached: detached)
    }

    @Test("a command and its seat are one row, whatever each calls it")
    func command() {
        #expect(BoxRun.running([Self.note("bash"), Self.note("npm")], seats: [Self.seat("shell"), Self.seat("shell")], now: Self.now)
            == [.init(agent: "bash", place: "pts/4", seconds: 60), .init(agent: "npm", place: "pts/4", seconds: 60)])
    }

    @Test("an agent and its seat are one row under either name")
    func agent() {
        #expect(BoxRun.running([Self.note("antigravity")], seats: [Self.seat("agy")], now: Self.now).map(\.agent)
            == ["antigravity"])
    }

    @Test("a seat no terminal holds has a row of its own")
    func others() {
        let running = BoxRun.running(
            [Self.note("claude")], seats: [Self.seat("claude"), Self.seat("codex", detached: true), Self.seat("pi")],
            now: Self.now)
        #expect(running == [
            .init(agent: "claude", place: "pts/4", seconds: 60),
            .init(agent: "codex", place: "stepped away (Ctrl-] d)", seconds: nil),
            .init(agent: "pi", place: nil, seconds: nil),
        ])
    }
}
