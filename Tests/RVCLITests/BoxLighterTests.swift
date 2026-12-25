import RVDomain
import RVIsolation
import RVSecrets
import Testing

@testable import RVCLI

/// The lighter box on Linux: asked for each time, and never started by
/// anything but a yes or `--lighter`.
@Suite("rv box's lighter box on Linux")
struct BoxLighterTests {
    private static let app = "/home/chris/code/app"
    private static let noKVM = BoxAgentPreflightResult(
        microVM: false, line: "", reason: "this machine has no KVM", fix: "turn it on")
    private static let again = "rv box --lighter -- npm test"

    private static func offer(_ cage: Result<Int, LinuxWallChoice.NoWall>, isTerminal: Bool = true) -> BoxLighter.Offer {
        BoxLighter.offer(vm: noKVM, cage: cage, isTerminal: isTerminal, agent: "npm", again: again)
    }

    private static func start(
        _ words: [String], linux: Bool = false, mac: Bool = false, lighter: Bool = true, profile: String? = nil,
        policy: RuntimeResourcePolicy = .empty, host: BoxHost = .linux, onPath: Bool = true
    ) -> Result<BoxStart, BoxRefusal> {
        BoxPlan.start(
            linux: linux, mac: mac, lighter: lighter, profile: profile, captured: words,
            surroundings: BoxSurroundings(
                host: host, workingDirectory: app, home: "/home/chris", policy: policy, hasGitEntry: { $0 == app },
                findOnPath: { onPath ? BoxPathHit(path: "/usr/local/bin/" + $0, resolved: "/opt/\($0)/\($0)") : nil }))
    }

    // MARK: Asking

    @Test("at a terminal rv says why, what the lighter box is, and asks")
    func asks() throws {
        guard case .ask(let words) = Self.offer(.success(7)) else {
            Issue.record("rv did not ask")
            return
        }
        #expect(words == """
            ◐ This machine can't run rv's virtual machine: this machine has no KVM.
              > turn it on

              npm can run in a lighter box instead.
              It can't write outside its copy of the project, and it reaches the internet only through rv.
              It shares this machine's kernel, so a kernel bug could let it out.
              It can read system files such as /etc, and see some details of what else is running.


            """)
    }

    @Test("what an older kernel leaves open is said before the question")
    func gap() {
        guard case .ask(let old) = Self.offer(.success(4)), case .ask(let new) = Self.offer(.success(5)) else {
            Issue.record("rv did not ask")
            return
        }
        #expect(old.contains("On this kernel (older than 6.10) it can also control the devices it may open."))
        #expect(new.contains("older than") == false)
    }

    @Test("only a yes starts it", arguments: [
        ("y", true), ("Y", true), ("yes", true), (" Yes ", true),
        ("", false), (nil, false), ("n", false), ("no", false), ("ye", false), ("yess", false), ("y y", false), ("1", false),
        ("sure", false), ("true", false),
    ] as [(String?, Bool)])
    func accepts(answer: String?, starts: Bool) {
        #expect(BoxLighter.accepts(answer) == starts)
    }

    @Test("without a terminal nothing is asked and nothing starts; rv names the command that would")
    func noTerminal() {
        #expect(Self.offer(.success(7), isTerminal: false) == .refuse(BoxRefusal(
            why: "No box can start here: this machine has no KVM.",
            fix: "a lighter box, which shares this machine's kernel, can: rv box --lighter -- npm test")))
    }

    @Test("where the lighter box can't start either, rv offers none", arguments: [false, true])
    func neither(isTerminal: Bool) {
        for reason in [LinuxWallChoice.NoWall.landlockTooOld(abi: 3), .noLandlock, .connectorBlocked, .cageHelperUnavailable] {
            #expect(Self.offer(.failure(reason), isTerminal: isTerminal) == .refuse(BoxPlan.noBoxHere(Self.noKVM)))
        }
        guard case .refuse(let root) = Self.offer(.failure(.cageAsRoot), isTerminal: isTerminal) else {
            Issue.record("root was asked")
            return
        }
        #expect(root.fix == "an ordinary account, not root, can use rv's lighter box here")
    }

    @Test("--lighter where it can't start says why, and what to do", arguments: [
        (LinuxWallChoice.NoWall.cageAsRoot, "run rv from an ordinary account"),
        (.landlockTooOld(abi: 3), "rv doctor"),
        (.cageHelperUnavailable, "reinstall rv: curl -fsSL https://rykanv.com/install | sh"),
    ])
    func refusal(reason: LinuxWallChoice.NoWall, fix: String) {
        let refusal = BoxLighter.refusal(reason)
        #expect(refusal.why == "The lighter box can't start here: \(reason.summary)." && refusal.fix == fix)
        #expect(refusal.exitCode == 1)
    }

    // MARK: The flag

    @Test("without the flag the plan is the VM's: nothing picks the lighter box by itself")
    func neverByItself() throws {
        for words in [["claude"], ["--", "npm", "test"], []] {
            #expect(try BoxPlanTests.launch(Self.start(words, lighter: false)).wall == .linux)
            #expect(try BoxPlanTests.launch(Self.start(words)).wall == .lighter)
        }
    }

    @Test("the lighter box runs this machine's own programs, by the name they were found under")
    func programs() throws {
        let command = try BoxPlanTests.launch(Self.start(["--", "npm", "test"]))
        #expect((command.executable, command.arguments) == ("/usr/local/bin/npm", ["test"]))
        let agent = try BoxPlanTests.launch(Self.start(["claude", "--model", "x"]))
        #expect(agent.executable == "/usr/local/bin/claude" && agent.agentName == "claude")
        let missing = try BoxPlanTests.refusal(Self.start(["claude"], onPath: false))
        #expect(missing.why == "No claude on your PATH, and a lighter box has only this machine's programs.")
        #expect(missing.fix == "rv box --lighter -- /full/path/to/claude")
    }

    @Test("two walls, a Mac, or nothing to run: refused")
    func refusals() throws {
        #expect(try BoxPlanTests.refusal(Self.start(["claude"], linux: true)).why == "Pick one wall: --linux or --lighter.")
        #expect(try BoxPlanTests.refusal(Self.start(["claude"], mac: true)).exitCode == 64)
        #expect(try BoxPlanTests.refusal(Self.start(["claude"], host: .mac)) == BoxLighter.needsLinux)
        let list = BoxPlan.checkFlags(
            linux: false, mac: false, lighter: true, profile: nil, target: .list([]), host: .linux)
        #expect(list?.why == "--lighter needs something to run." && list?.exitCode == 64)
    }

    @Test("a profile that shares files of this computer is refused, not half used")
    func hostFiles() throws {
        let policy = RuntimeResourcePolicy(profiles: [
            RuntimeResourceProfile(
                id: "claude", projects: [Self.app],
                executableLinks: [.init(name: "claude", target: "/usr/bin/claude")]),
        ])
        let refusal = try BoxPlanTests.refusal(Self.start(["--", "true"], profile: "claude", policy: policy))
        #expect(refusal.why == "Profile claude shares host files, which a box on Linux doesn't take.")
        #expect(try BoxPlanTests.launch(Self.start(["--", "true"], policy: policy)).profile == nil)
    }

    @Test("the command that takes it without a question is one a shell reads back", arguments: [
        (["claude"], nil, "rv box --lighter claude"),
        (["--", "sh", "-c", "a b"], nil, "rv box --lighter -- sh -c 'a b'"),
        (["claude"], "keys", "rv box --lighter --profile keys claude"),
        ([], nil, "rv box --lighter"),
    ] as [([String], String?, String)])
    func again(words: [String], profile: String?, command: String) {
        #expect(BoxPlan.lighterCommand(words, profile: profile) == command)
    }

    // MARK: Words

    @Test("rv says which wall a box has, at its start and its end")
    func words() throws {
        let launch = try BoxPlanTests.launch(Self.start(["--", "true"]))
        #expect(BoxPlan.headerLine(launch, home: "/home/chris") == "◆ rv · lighter box for ~/code/app\n")
        #expect(BoxLighter.wallLine == "  ◐ wall      a lighter box: it shares this machine's kernel")
        #expect(BoxEndRender.stoppedBoxStep(memoryMiB: nil, lighter: true, host: .linux) == "Stopped   lighter box")
    }

    @Test("the lighter box is no VM: what depends on one is not done")
    func wall() {
        #expect(BoxWall.lighter.isVM == false && BoxWall.linux.isVM && BoxWall.mac.isVM && BoxWall.cage.isVM == false)
        #expect(BoxWall.lighter.microVM(on: .linux) == nil)
    }
}
