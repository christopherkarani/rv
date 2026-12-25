import Foundation
import Testing
@testable import RVIsolation

/// The runner's box plans (1.3 1.4 1.5 1.6 1.9), shared with rv-microvm by
/// symlink. The Mac runner compiles the same file.
@Suite("Box VM boot")
struct BoxVMBootTests {
    static let idText = String(repeating: "ab", count: 16)
    static let id = BoxProjectID(idText)!
    static let layout = BoxProjectVMLayout(stateRoot: "/state", project: id)

    static func request(project: String = "/Users/me/app", publish: [Int] = []) -> BoxRunRequest {
        BoxRunRequest(project: project, id: id, agent: "claude", publishPorts: publish)
    }

    // MARK: request

    @Test func noBoxFlagsIsAClassicRun() throws {
        #expect(try BoxRunRequest.validate(project: nil, id: nil, agent: nil, publishPorts: []).get() == nil)
        #expect(BoxRunRequest.validate(project: nil, id: nil, agent: nil, publishPorts: [3000]) == .failure(.publishWithoutBox))
    }

    @Test func boxFlagsGoTogether() {
        #expect(BoxRunRequest.validate(project: "/p", id: nil, agent: "claude", publishPorts: []) == .failure(.incomplete))
        #expect(BoxRunRequest.validate(project: "/p", id: Self.idText, agent: nil, publishPorts: []) == .failure(.incomplete))
    }

    @Test func requestFieldsAreChecked() throws {
        #expect(BoxRunRequest.validate(project: "rel", id: Self.idText, agent: "claude", publishPorts: [])
            == .failure(.projectNotAbsolute("rel")))
        #expect(BoxRunRequest.validate(project: "/", id: Self.idText, agent: "claude", publishPorts: [])
            == .failure(.projectNotAbsolute("/")))
        #expect(BoxRunRequest.validate(project: "/p", id: "../x", agent: "claude", publishPorts: []) == .failure(.invalidID("../x")))
        #expect(BoxRunRequest.validate(project: "/p", id: Self.idText, agent: "Claude", publishPorts: [])
            == .failure(.invalidAgent("Claude")))
        #expect(BoxRunRequest.validate(project: "/p", id: Self.idText, agent: "a/b", publishPorts: [])
            == .failure(.invalidAgent("a/b")))
        #expect(BoxRunRequest.validate(project: "/p", id: Self.idText, agent: "agy", publishPorts: [0])
            == .failure(.invalidPublishPort(0)))
        #expect(BoxRunRequest.validate(project: "/p", id: Self.idText, agent: "agy", publishPorts: [3000, 3000])
            == .failure(.duplicatePublishPort(3000)))
        let ok = try #require(try BoxRunRequest.validate(
            project: "/p", id: Self.idText, agent: "codex", publishPorts: [5173]).get())
        #expect(ok.id == Self.id && ok.agent == "codex" && ok.publishPorts == [5173])
        #expect(ok.homeStage == nil)
    }

    @Test func homeStageTokenIsChecked() throws {
        let token = String(repeating: "7", count: 32)
        let ok = try #require(try BoxRunRequest.validate(
            project: "/p", id: Self.idText, agent: "codex", publishPorts: [], homeStage: token).get())
        #expect(ok.homeStage == token)
        #expect(BoxRunRequest.validate(project: "/p", id: Self.idText, agent: "codex", publishPorts: [], homeStage: "../x")
            == .failure(.invalidHomeStage("../x")))
        #expect(BoxRunRequest.validate(project: nil, id: nil, agent: nil, publishPorts: [], homeStage: token)
            == .failure(.incomplete))
        // The attach wire carries it; an older request without it decodes.
        let request = BoxAttachRequest(
            project: "/p", image: "i", agent: "codex", command: ["/usr/local/bin/codex"], environment: [],
            terminal: false, relayPorts: [], publishPorts: [], homeStage: token)
        let decoded = try JSONDecoder().decode(BoxAttachRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded.homeStage == token)
        let old = #"{"schema":1,"project":"/p","image":"i","agent":"codex","command":["/x"],"environment":[],"terminal":false,"terminalEnvironment":[],"relayPorts":[],"publishPorts":[]}"#
        #expect(try JSONDecoder().decode(BoxAttachRequest.self, from: Data(old.utf8)).homeStage == nil)
    }

    // MARK: boot plan

    @Test func firstBootSharesTheRealFolderReadOnlyAndSeeds() throws {
        let plan = try BoxVMBoot.plan(
            request: Self.request(), layout: Self.layout, home: "/home/rv", user: "rv", seeded: false,
            treeBytes: 1 << 20, servicePorts: [41000, 41001], grants: BoxPortGrants()
        ).get()
        #expect(plan.sourceShare == "/Users/me/app")
        #expect(plan.planText.contains("seed\t/run/rv/source\t/rv/project/tree\t/rv/project/.seeded\n"))
        #expect(plan.planText.hasPrefix("no-nic\n"))
        #expect(plan.initArguments == ["/usr/local/sbin/rv-box-init", "/run/rv/box/plan"])
        #expect(plan.bootDirectory == "\(Self.layout.directory)/boot")
        #expect(plan.relayPorts == [41000, 41001])
        // The share goes right after the seed: a warm VM outlives the
        // session whose masked volume it was, and the real folder returns.
        #expect(plan.planText.contains(
            "seed\t/run/rv/source\t/rv/project/tree\t/rv/project/.seeded\nunmount\t/run/rv/source\n"))
        #expect(plan.homeStageShare == "\(Self.layout.directory)/home-stage")
        #expect(plan.homeStageShare == Self.layout.homeStage)
        // One Claude login folder for every box on this Mac, outside any
        // one project's directory, so each project is signed in already.
        #expect(plan.claudeLoginShare == "/state/claude-login")
        #expect(plan.claudeLoginShare.hasPrefix(Self.layout.directory) == false)
    }

    @Test func laterBootsShareTheFolderToRefreshNotToCopy() throws {
        let plan = try BoxVMBoot.plan(
            request: Self.request(), layout: Self.layout, home: "/home/rv", user: "rv", seeded: true,
            treeBytes: 0, servicePorts: [41000], grants: BoxPortGrants()
        ).get()
        // Live folder: every start reads the folder's changes, then the
        // share goes before anything else runs.
        #expect(plan.sourceShare == "/Users/me/app")
        #expect(!plan.planText.contains("seed\t"))
        #expect(plan.planText.contains(
            "refresh\t/run/rv/source\t/rv/project/tree\t/rv/project/.rv-synced\nunmount\t/run/rv/source\n"))
        #expect(plan.homeStageShare == Self.layout.homeStage)
    }

    @Test func exportLeavesEverySkippedFolderOut() {
        let arguments = BoxProjectExport.guestArguments(projectPath: "/Users/me/app")
        for folder in BoxGuestPlan.copySkippedFolders { #expect(arguments.contains("--exclude=\(folder)")) }
    }

    @Test func disksAttachInContainerizationOrder() throws {
        let plan = try BoxVMBoot.plan(
            request: Self.request(), layout: Self.layout, home: "/home/rv", user: "rv", seeded: false,
            treeBytes: 0, servicePorts: [], grants: BoxPortGrants()
        ).get()
        #expect(plan.disks.map(\.role) == [.project, .home, .build])
        #expect(plan.disks.map(\.guestDevice) == ["/dev/vdc", "/dev/vdd", "/dev/vde"])
        #expect(plan.disks.map(\.guestMount) == ["/rv/project", "/home/rv", "/rv/build"])
        #expect(plan.disks.map(\.hostPath) == [Self.layout.projectDisk, Self.layout.homeDisk, Self.layout.buildDisk])
        #expect(plan.disks[0].bytes == BoxDiskSizing.minimumProjectDiskBytes)
        // The guest init's mount lines name the same devices the runtime attached.
        #expect(plan.planText.contains("mount\t/dev/vdc\t/rv/project\n"))
        #expect(plan.planText.contains("mount\t/dev/vdd\t/home/rv\n"))
        #expect(plan.planText.contains("mount\t/dev/vde\t/rv/build\n"))
    }

    @Test("on Firecracker the same disks have other names, and the login's folder is not one of them")
    func firecrackerDisks() throws {
        let plan = try BoxVMBoot.plan(
            request: Self.request(), layout: Self.layout, home: "/home/rv", user: "rv", seeded: true,
            treeBytes: 0, servicePorts: [], grants: BoxPortGrants(), devices: .firecracker
        ).get()
        #expect(plan.disks.map(\.role) == [.project, .home, .build])
        #expect(plan.disks.map(\.guestDevice) == ["/dev/vdb", "/dev/vdc", "/dev/vdd"])
        // One folder for every project, outside each project's own.
        #expect(plan.claudeLoginShare.hasPrefix(Self.layout.directory) == false)
        #expect(plan.planText.contains(BoxClaudeLogin.guestDirectory) == false)
        // The scratch disk is rv-guest-init's alone.
        #expect(plan.planText.contains("/dev/vde") == false)
    }

    @Test func firecrackerKeepsItsDeviceNames() throws {
        let steps = try BoxGuestPlan.steps(projectPath: "/p", home: "/home/rv", seeded: true).get()
        #expect(steps.contains(.mountDisk(device: "/dev/vdb", at: "/rv/project")))
    }

    @Test func grantedMacPortsJoinTheRelaysAndPublishedPortsMustNotCollide() throws {
        let grants = BoxPortGrants(allowed: [5432])
        let plan = try BoxVMBoot.plan(
            request: Self.request(publish: [3000]), layout: Self.layout, home: "/home/rv", user: "rv",
            seeded: true, treeBytes: 0, servicePorts: [41000], grants: grants
        ).get()
        #expect(plan.relayPorts == [41000, 5432])
        #expect(plan.publishPorts == [3000])
        let taken = BoxVMBoot.plan(
            request: Self.request(publish: [5432]), layout: Self.layout, home: "/home/rv", user: "rv",
            seeded: true, treeBytes: 0, servicePorts: [41000], grants: grants)
        #expect(taken == .failure(.publishPortTaken(5432)))
        let service = BoxVMBoot.plan(
            request: Self.request(publish: [41000]), layout: Self.layout, home: "/home/rv", user: "rv",
            seeded: true, treeBytes: 0, servicePorts: [41000], grants: grants)
        #expect(service == .failure(.publishPortTaken(41000)))
    }

    @Test func relayAndPublishShareTheGuestRelayBound() {
        let result = BoxVMBoot.plan(
            request: Self.request(publish: [3000, 3001, 3002, 3003, 3004, 3005, 3006]), layout: Self.layout,
            home: "/home/rv", user: "rv", seeded: true, treeBytes: 0, servicePorts: [41000, 41001],
            grants: BoxPortGrants())
        #expect(result == .failure(.tooManyPorts(9)))
    }

    @Test func bootRefusesWhatTheGuestPlanRefuses() {
        let reserved = BoxVMBoot.plan(
            request: Self.request(project: "/home/rv/app"), layout: Self.layout, home: "/home/rv", user: "rv",
            seeded: true, treeBytes: 0, servicePorts: [], grants: BoxPortGrants())
        #expect(reserved == .failure(.guestPlan(.projectPathReserved)))
        let other = BoxProjectVMLayout(stateRoot: "/state", project: BoxProjectID(String(repeating: "c", count: 32))!)
        #expect(BoxVMBoot.plan(
            request: Self.request(), layout: other, home: "/home/rv", user: "rv", seeded: true, treeBytes: 0,
            servicePorts: [], grants: BoxPortGrants()) == .failure(.layoutMismatch))
        #expect(BoxVMBoot.plan(
            request: Self.request(), layout: Self.layout, home: "/home/rv", user: "root:0", seeded: true,
            treeBytes: 0, servicePorts: [], grants: BoxPortGrants()) == .failure(.userUnusable("root:0")))
    }

    // MARK: record

    @Test func recordRoundTripsAndSeedNeedsTheDisk() throws {
        let record = BoxVMRecord(seeded: true, image: "ghcr.io/christopherkarani/rv-agent:2026.12.0", allowedPorts: [5432])
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(BoxVMRecord.self, from: data) == record)
        #expect(record.skipsSeed(projectDiskExists: true))
        #expect(!record.skipsSeed(projectDiskExists: false))
        #expect(!BoxVMRecord().skipsSeed(projectDiskExists: true))
        #expect(record.grants.decide(5432, .boxToMac, reserved: []) == .open)
    }

    // MARK: egress

    @Test func proxiesMustNameARelayedLoopbackPort() {
        let ok = ["HTTPS_PROXY=http://rv:secret@127.0.0.1:41000", "http_proxy=http://localhost:41000/", "TERM=x"]
        #expect(BoxEgressCheck.refusal(environment: ok, relayPorts: [41000]) == nil)
        #expect(BoxEgressCheck.refusal(environment: ["HTTPS_PROXY=http://127.0.0.1:9"], relayPorts: [41000]) != nil)
        #expect(BoxEgressCheck.refusal(environment: ["HTTPS_PROXY=http://proxy.corp:41000"], relayPorts: [41000]) != nil)
        #expect(BoxEgressCheck.refusal(environment: ["ALL_PROXY=garbage"], relayPorts: [41000]) != nil)
        #expect(BoxEgressCheck.refusal(environment: ["NO_PROXY=localhost"], relayPorts: []) == nil)
    }

    @Test func loopbackPortParsing() {
        #expect(BoxEgressCheck.loopbackPort("http://127.0.0.1:8080") == 8080)
        #expect(BoxEgressCheck.loopbackPort("HTTP://u:p@w@LOCALHOST:8080/x?y") == 8080)
        #expect(BoxEgressCheck.loopbackPort("http://[::1]:1") == 1)
        #expect(BoxEgressCheck.loopbackPort("http://127.0.0.1") == nil)
        #expect(BoxEgressCheck.loopbackPort("http://127.0.0.1:0") == nil)
        #expect(BoxEgressCheck.loopbackPort("http://127.0.0.1:99999") == nil)
        #expect(BoxEgressCheck.loopbackPort("http://127.0.0.2:80") == nil)
        #expect(BoxEgressCheck.loopbackPort("ftp://127.0.0.1:21") == nil)
        #expect(BoxEgressCheck.loopbackPort("127.0.0.1:80") == nil)
    }

    // MARK: terminal

    @Test func terminalKeepsTheMacsTermWhenPlain() {
        let pairs = BoxTerminalEnvironment.entries(term: "xterm-ghostty", colorTerm: "truecolor")
        #expect(pairs.map(\.name) == ["TERM", "COLORTERM"])
        #expect(pairs.map(\.value) == ["xterm-ghostty", "truecolor"])
        #expect(BoxTerminalEnvironment.entries(term: nil, colorTerm: nil).map(\.value) == ["xterm-256color"])
        #expect(BoxTerminalEnvironment.entries(term: "x;rm -rf /", colorTerm: "yes").map(\.value) == ["xterm-256color"])
        #expect(BoxTerminalEnvironment.entries(term: "", colorTerm: "24bit").map(\.value) == ["xterm-256color", "24bit"])
    }

    @Test func detachKeys() {
        var keys = BoxDetachKeys()
        #expect(keys.feed(Array("ls\r".utf8)) == (Array("ls\r".utf8), false))
        #expect(keys.feed([0x1d, 0x1d]) == ([0x1d], false))
        #expect(keys.feed([0x1d, 0x61]) == ([0x1d, 0x61], false))
        #expect(keys.feed([0x61, 0x1d, 0x64, 0x62]) == ([0x61], true))
    }

    @Test func detachKeysAcrossChunks() {
        var keys = BoxDetachKeys()
        #expect(keys.feed([0x1d]) == ([], false))
        #expect(keys.feed([0x64]) == ([], true))
        var other = BoxDetachKeys()
        #expect(other.feed([0x1d]) == ([], false))
        #expect(other.feed([0x03]) == ([0x1d, 0x03], false))
        // Esc reaches the agent when it is pressed, not with the next key.
        for chunks: [[UInt8]] in [[[0x1d], [0x1b]], [[0x1d, 0x1b]]] {
            var escape = BoxDetachKeys()
            #expect(chunks.flatMap { escape.feed($0).forward } == [0x1d, 0x1b])
            #expect(escape.feed([0x64]) == ([0x64], false))
        }
    }

    @Test("Ctrl-] d still steps away while the mouse moves")
    func detachKeysAroundMouseReports() {
        let sgr = Array("\u{1b}[<35;12;7M".utf8)
        var keys = BoxDetachKeys()
        #expect(keys.feed([0x1d] + sgr + sgr + [0x64]) == (sgr + sgr, true))
        // Split across reads, mid-report.
        var split = BoxDetachKeys()
        #expect(split.feed([0x1d, 0x1b, 0x5b]) == ([], false))
        #expect(split.feed(Array("<0;1;2m".utf8)) == (Array("\u{1b}[<0;1;2m".utf8), false))
        #expect(split.feed([0x64]) == ([], true))
        // X10 mouse and focus reports.
        var x10 = BoxDetachKeys()
        #expect(x10.feed([0x1d, 0x1b, 0x5b, 0x4d, 0x23, 0x30, 0x31, 0x1b, 0x5b, 0x49, 0x64]) == ([0x1b, 0x5b, 0x4d, 0x23, 0x30, 0x31, 0x1b, 0x5b, 0x49], true))
        // An arrow key after Ctrl-] is typing: both go through, no step away.
        var arrow = BoxDetachKeys()
        #expect(arrow.feed([0x1d, 0x1b, 0x5b, 0x41, 0x64]) == ([0x1d, 0x1b, 0x5b, 0x41, 0x64], false))
        var escape = BoxDetachKeys()
        #expect(escape.feed([0x1d, 0x1b, 0x61]) == ([0x1d, 0x1b, 0x61], false))
    }

    @Test("stepping away leaves the agent's alternate screen and coming back returns to it")
    func terminalModesFollowTheAgent() {
        var modes = BoxTerminalModes()
        // Split across reads, with modes combined in one sequence.
        modes.feed(Array("hello\u{1b}[?10".utf8))
        modes.feed(Array("49h\u{1b}[?1002;1006h\u{1b}[?25l\u{1b}[>1u\u{1b}[?2004h\u{1b}[?2004l".utf8))
        #expect(modes.on == [1049, 1002, 1006])
        #expect(modes.keyboard == 1)
        #expect(String(decoding: modes.leaving, as: UTF8.self) == "\u{1b}[<u\u{1b}[?1002l\u{1b}[?1006l\u{1b}[?1049l")
        #expect(String(decoding: modes.restoring, as: UTF8.self) == "\u{1b}[?1049h\u{1b}[?1002h\u{1b}[?1006h\u{1b}[>1u")
        modes.feed(Array("\u{1b}[<u\u{1b}[?1049l\u{1b}[?1002l\u{1b}[?1006l".utf8))
        #expect(modes.on.isEmpty && modes.keyboard == nil)
        #expect(modes.leaving.isEmpty && modes.restoring.isEmpty)
        // A plain inline agent (no alternate screen) is left as it is.
        var inline = BoxTerminalModes()
        inline.feed(Array("\u{1b}[31mred\u{1b}[0m\u{1b}[2K\u{1b}]0;title\u{07}".utf8))
        #expect(inline.leaving.isEmpty)
    }

    // MARK: warm holder

    @Test func firstAgentBootsLaterOnesReuseAndTakeSeats() {
        var holder = BoxWarmHolder()
        #expect(holder.admit(agent: "claude", relayPorts: [1, 2], now: 0)
            == .start(session: 1, ordinal: 0, stopFirst: false, action: .boot))
        #expect(holder.admit(agent: "codex", relayPorts: [1, 2], now: 1)
            == .start(session: 2, ordinal: 1, stopFirst: false, action: .nothing))
        holder.ready(now: 2)
        #expect(holder.warmth == .warm(attached: 2))
        #expect(holder.admit(agent: "agy", relayPorts: [1, 2], now: 3)
            == .start(session: 3, ordinal: 2, stopFirst: false, action: .reattach))
        holder.end(2, now: 4)
        // The freed seat is reused.
        #expect(holder.admit(agent: "codex", relayPorts: [1, 2], now: 5)
            == .start(session: 4, ordinal: 1, stopFirst: false, action: .reattach))
    }

    /// No session, no VM: an idle VM would keep relays to Mac ports that
    /// belonged to a run that ended, so the last session's end stops it.
    @Test func theLastSessionEndingStopsTheVMAndTheNextRunBoots() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        holder.ready(now: 1)
        #expect(holder.end(1, now: 100) == .stop)
        #expect(holder.warmth == .cold)
        #expect(holder.admit(agent: "claude", relayPorts: [2], now: 800)
            == .start(session: 2, ordinal: 0, stopFirst: false, action: .boot))
    }

    @Test func detachedSessionsKeepTheVMAwakeAndReattach() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        holder.ready(now: 0)
        holder.detach(1)
        #expect(holder.warmth == .warm(attached: 1))
        #expect(holder.admit(agent: "claude", relayPorts: [1], now: 10_001) == .reattach(session: 1))
        #expect(holder.sessions.first?.detached == false)
    }

    /// A busy VM is never restarted for another run's rv services: that
    /// run joins it on a spare relay lane instead (``BoxSeatLanes``).
    @Test func otherServicesJoinABusyVMAndRestartOnlyAnIdleOne() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        holder.ready(now: 0)
        #expect(holder.admit(agent: "codex", relayPorts: [2], now: 1)
            == .start(session: 2, ordinal: 1, stopFirst: false, action: .reattach, lane: 0, lanePorts: [2]))
        #expect(holder.bootedRelayPorts == [1])
        #expect(holder.end(1, now: 2) == .nothing)
        #expect(holder.end(2, now: 3) == .stop)
        #expect(holder.admit(agent: "codex", relayPorts: [2], now: 4)
            == .start(session: 3, ordinal: 0, stopFirst: false, action: .boot))
        #expect(holder.bootedRelayPorts == [2])
    }

    @Test func lostVMForgetsEverything() {
        var holder = BoxWarmHolder()
        _ = holder.admit(agent: "claude", relayPorts: [1], now: 0)
        holder.lost()
        #expect(holder.sessions.isEmpty && holder.warmth == .cold)
        #expect(holder.admit(agent: "claude", relayPorts: [1], now: 1)
            == .start(session: 2, ordinal: 0, stopFirst: false, action: .boot))
    }

    @Test func holderSocketIsShortAndPerUser() {
        let path = BoxHolderPaths.socket(uid: 501, project: Self.id)
        #expect(path == "/tmp/rvbox-501/\(Self.idText).sock")
        #expect(path.utf8.count < 104)
    }

    @Test func seatWorktreeKeepsPathsOutOfTheScript() {
        let argv = BoxAgentSeat.seatArguments(
            projectPath: "/p q", directory: "/rv/project/worktrees/codex-1", branch: "rv/codex-1",
            home: "/home/rv/.rv-seats/codex-1")
        #expect(argv[0] == "/bin/sh")
        #expect(!argv[2].contains("/p q") && !argv[2].contains("codex-1"))
        #expect(Array(argv.suffix(4))
            == ["/p q", "/rv/project/worktrees/codex-1", "rv/codex-1", "/home/rv/.rv-seats/codex-1"])
    }

    // MARK: attach wire

    @Test func framesRoundTripInPieces() throws {
        let frames: [BoxAttachFrame] = [
            .request(Array("{}".utf8)), .started, .proceed, .reattached, .resize(columns: 120, rows: 40), .signal(2),
            .signal(-1), .exit(130), .detach, .detached, .refused(Array("no".utf8)), .note(Array("booting".utf8)),
            .stdin([0x1d, 0x03]), .stdinClosed, .stdout(Array("hi\r\n".utf8)), .stderr([]),
            .askPort(3000), .portAnswer(65535, .none), .portAnswer(3000, .yes), .portAnswer(1024, .no), .showPage(5173),
        ]
        let bytes = frames.flatMap(\.encoded)
        var decoder = BoxAttachFrame.Decoder()
        var out: [BoxAttachFrame] = []
        for byte in bytes {
            decoder.feed([byte])
            while case .success(let frame?) = decoder.next() { out.append(frame) }
        }
        #expect(out == frames)
        var whole = BoxAttachFrame.Decoder()
        whole.feed(bytes)
        var again: [BoxAttachFrame] = []
        while case .success(let frame?) = whole.next() { again.append(frame) }
        #expect(again == frames)
    }

    @Test func malformedFramesAreRefused() {
        var unknown = BoxAttachFrame.Decoder()
        unknown.feed([0x42, 0, 0, 0, 0])
        #expect(unknown.next() == .failure(.unknownType(0x42)))
        var large = BoxAttachFrame.Decoder()
        large.feed([1, 0x7f, 0xff, 0xff, 0xff])
        #expect(large.next() == .failure(.tooLarge(0x7fff_ffff)))
        var bad = BoxAttachFrame.Decoder()
        bad.feed([6, 0, 0, 0, 1, 9])
        #expect(bad.next() == .failure(.badLength(type: 6, length: 1)))
        // Only a yes is a yes, and a port fits sixteen bits.
        for wrong: [UInt8] in [[17, 0, 0, 0, 4, 0x0b, 0xb8, 0, 3], [17, 0, 0, 0, 4, 0x0b, 0xb8, 1, 1], [16, 0, 0, 0, 4, 0, 1, 0, 0]] {
            var decoder = BoxAttachFrame.Decoder()
            decoder.feed(wrong)
            #expect(decoder.next() == .failure(.badLength(type: wrong[0], length: 4)))
        }
    }

    @Test func bigOutputIsChunked() {
        let bytes = [UInt8](repeating: 7, count: BoxAttachFrame.maxPayload * 2 + 3)
        let frames = BoxAttachFrame.chunked(bytes, BoxAttachFrame.stdout)
        #expect(frames.count == 3)
        #expect(frames.last == .stdout([7, 7, 7]))
        #expect(BoxAttachFrame.chunked([], BoxAttachFrame.stdout).isEmpty)
    }

    @Test func backlogKeepsTheNewestBytes() {
        var backlog = BoxOutputBacklog(capacity: 4)
        backlog.append([1, 2, 3])
        backlog.append([4, 5, 6])
        #expect(backlog.drain() == [3, 4, 5, 6])
        #expect(backlog.drain().isEmpty)
    }

    @Test func requestIsJSON() throws {
        let request = BoxAttachRequest(
            project: "/p", image: "ghcr.io/christopherkarani/rv-agent:2026.12.0", agent: "claude",
            command: ["/usr/local/bin/claude"], environment: ["A=b"],
            terminal: true, terminalEnvironment: ["TERM=xterm-256color"], relayPorts: [41000], publishPorts: [])
        let decoded = try JSONDecoder().decode(BoxAttachRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
        // rv's copy of the project, on Linux; a Mac's runs never name one.
        #expect(decoded.source == nil)
        var linux = request
        linux.source = "/home/me/.config/rv/box/copy"
        let sent = try JSONDecoder().decode(BoxAttachRequest.self, from: JSONEncoder().encode(linux))
        #expect(sent == linux && sent != request)
    }
}
