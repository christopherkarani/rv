import Foundation
import Testing
@testable import RVIsolation

/// Plan pieces 1.3, 1.6, 1.7, 1.9: the per-project VM's pure plans.
@Suite("Box project VM")
struct BoxProjectVMTests {
    static let id = BoxProjectID(String(repeating: "ab", count: 16))!

    // MARK: identity and layout

    @Test func projectIDForm() {
        #expect(BoxProjectID(String(repeating: "a", count: 16)) != nil)
        #expect(BoxProjectID(String(repeating: "a", count: 15)) == nil)
        #expect(BoxProjectID(String(repeating: "a", count: 65)) == nil)
        #expect(BoxProjectID("ABCDEF0123456789") == nil)
        #expect(BoxProjectID("../../../../etc/x") == nil)
    }

    @Test func oneStableIDPerProject() throws {
        let a = try #require(BoxProjectIdentity.id(forCanonicalProject: "/Users/me/app"))
        #expect(a == BoxProjectIdentity.id(forCanonicalProject: "/Users/me/app"))
        #expect(a != BoxProjectIdentity.id(forCanonicalProject: "/Users/me/app2"))
        #expect(a.rawValue.count == 32)
    }

    @Test func layoutKeepsEachProjectsDisksApart() {
        let layout = BoxProjectVMLayout(stateRoot: "/Users/me/.config/rv/microvm/", project: Self.id)
        let dir = "/Users/me/.config/rv/microvm/projects/\(Self.id.rawValue)"
        #expect(layout.directory == dir)
        #expect(layout.projectDisk == "\(dir)/project.ext4")
        #expect(layout.homeDisk == "\(dir)/home.ext4")
        #expect(layout.buildDisk == "\(dir)/build.ext4")
        #expect(layout.stateFile == "\(dir)/vm.json")
        #expect(layout.lockFile == "\(dir)/vm.lock")
    }

    @Test func projectDiskSizing() {
        let gib = BoxDiskSizing.gibibyte
        #expect(BoxDiskSizing.projectDiskBytes(treeBytes: 0) == 8 * gib)
        #expect(BoxDiskSizing.projectDiskBytes(treeBytes: 3 * gib) == 9 * gib)
        #expect(BoxDiskSizing.projectDiskBytes(treeBytes: 3 * gib + 1) == 10 * gib)
        #expect(BoxDiskSizing.projectDiskBytes(treeBytes: .max) % gib == 0)
    }

    // MARK: guest plan (1.3, 1.4, 1.7)

    @Test func firstBootSeedsThePrivateCopyAtTheSamePath() throws {
        let steps = try BoxGuestPlan.steps(projectPath: "/Users/me/app", home: "/home/rv", seeded: false).get()
        #expect(steps.first == .requireNoNetworkInterface)
        #expect(steps.contains(.seedOnce(source: "/run/rv/source", destination: "/rv/project/tree", marker: "/rv/project/.seeded")))
        #expect(steps.contains(.bind(source: "/rv/project/tree", target: "/Users/me/app")))
        let seed = try #require(steps.firstIndex { if case .seedOnce = $0 { return true } else { return false } })
        let bind = try #require(steps.firstIndex(of: .bind(source: "/rv/project/tree", target: "/Users/me/app")))
        #expect(seed < bind)
        // The real folder is only ever the read-only seed source; nothing
        // mounts over the real path except the private copy's bind.
        let overProject = steps.filter { if case .bind(_, "/Users/me/app") = $0 { return true } else { return false } }
        #expect(overProject.count == 1)
        #expect(BoxGuestPlan.needsSourceShare(seeded: false))
    }

    @Test func laterBootsRefreshFromTheFolderInsteadOfCopyingItAgain() throws {
        let steps = try BoxGuestPlan.steps(projectPath: "/Users/me/app", home: "/home/rv", seeded: true).get()
        #expect(!steps.contains { if case .seedOnce = $0 { return true } else { return false } })
        // Live folder: the folder's changes since the last start come in.
        let refresh = try #require(steps.firstIndex(
            of: .refresh(source: "/run/rv/source", destination: "/rv/project/tree", state: "/rv/project/.rv-synced")))
        let unmount = try #require(steps.firstIndex(of: .unmount(path: "/run/rv/source")))
        let bind = try #require(steps.firstIndex(of: .bind(source: "/rv/project/tree", target: "/Users/me/app")))
        #expect(refresh < unmount && unmount < bind)
        // Before the build folders are bound over the tree.
        let build = try #require(steps.firstIndex(of: .mountDisk(device: "/dev/vdd", at: "/rv/build")))
        #expect(refresh < build)
        #expect(BoxGuestPlan.needsSourceShare(seeded: true))
    }

    @Test func refreshStepRendersForTheGuestInit() {
        let step = BoxGuestStep.refresh(source: "/run/rv/source", destination: "/rv/project/tree", state: "/rv/project/.rv-synced")
        #expect(step.line == "refresh\t/run/rv/source\t/rv/project/tree\t/rv/project/.rv-synced")
        // The seed writes the state the refresh reads: beside the marker.
        #expect((BoxGuestPlan.syncState as NSString).deletingLastPathComponent
            == (BoxGuestPlan.seedMarker as NSString).deletingLastPathComponent)
        #expect((BoxGuestPlan.syncState as NSString).lastPathComponent == ".rv-synced")
    }

    @Test func copySkippedFoldersHoldTheBuildFoldersAndNoSourceNames() {
        for folder in BoxGuestPlan.buildFolders { #expect(BoxGuestPlan.skipsInCopy(folder)) }
        for cache in [".next", "__pycache__", ".gradle", "DerivedData"] { #expect(BoxGuestPlan.skipsInCopy(cache)) }
        // Often checked in: always copied.
        for kept in ["dist", "build", "out", "src", ".git", "vendor", "lib"] { #expect(!BoxGuestPlan.skipsInCopy(kept)) }
        #expect(Set(BoxGuestPlan.copySkippedFolders).count == BoxGuestPlan.copySkippedFolders.count)
    }

    /// rv-box-init carries its own copy of the list (`skipped_folders`).
    @Test func guestInitSkipsTheSameFolders() throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Packages/rv-microvm/image/guest-init/rv-box-init")
        let text = try String(contentsOf: script, encoding: .utf8)
        let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("skipped_folders=\"") })
        let names = line.dropFirst("skipped_folders=\"".count).dropLast().split(separator: " ").map(String.init)
        #expect(names == BoxGuestPlan.copySkippedFolders)
        #expect(text.contains("\n        refresh)\n"))
    }

    @Test func homeAndBuildFoldersLiveOnTheirOwnDisks() throws {
        let steps = try BoxGuestPlan.steps(projectPath: "/Users/me/app", home: "/home/rv", seeded: true).get()
        #expect(steps.contains(.mountDisk(device: "/dev/vdc", at: "/home/rv")))
        #expect(steps.contains(.mountDisk(device: "/dev/vdd", at: "/rv/build")))
        for folder in ["node_modules", ".venv", "target", ".build"] {
            let bind = try #require(steps.firstIndex(of: .bind(source: "/rv/build/\(folder)", target: "/Users/me/app/\(folder)")))
            // The agent installs into it: owned by the guest user once made.
            let own = try #require(steps.firstIndex(of: .own(path: "/rv/build/\(folder)")))
            #expect(own > bind)
        }
    }

    @Test func renderedPlanMatchesTheGuestInitsFormat() throws {
        let steps = try BoxGuestPlan.steps(projectPath: "/Users/me/app", home: "/home/rv", seeded: false).get()
        let text = BoxGuestPlan.render(steps)
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.first == "no-nic")
        #expect(lines.contains("seed\t/run/rv/source\t/rv/project/tree\t/rv/project/.seeded"))
        #expect(lines.contains("mount\t/dev/vdb\t/rv/project"))
        #expect(text.hasSuffix("\n"))
        // Same verbs as guest-init/rv-box-init accepts.
        let verbs = Set(lines.map { String($0.split(separator: "\t").first ?? "") })
        #expect(verbs.isSubset(of: ["no-nic", "mount", "seed", "refresh", "unmount", "bind", "own"]))
    }

    @Test func unusableProjectPathsAreRefused() {
        func refusal(_ path: String) -> BoxGuestPlan.Refusal? {
            if case .failure(let r) = BoxGuestPlan.steps(projectPath: path, home: "/home/rv", seeded: false) { return r }
            return nil
        }
        #expect(refusal("relative") == .projectPathNotAbsolute)
        #expect(refusal("/") == .projectPathNotAbsolute)
        #expect(refusal("/a/../b") == .projectPathUnusable)
        #expect(refusal("/a\tb") == .projectPathUnusable)
        #expect(refusal("/rv/project") == .projectPathReserved)
        #expect(refusal("/home/rv/app") == .projectPathReserved)
        #expect(refusal("/home") == .projectPathReserved)
        #expect(refusal("/etc") == .projectPathReserved)
        #expect(refusal("/Users/me/app") == nil)
    }

    // MARK: warm lifecycle (1.6)

    @Test func coldStartBootsThenWarmStartsReattach() {
        var state = BoxVMWarmth.cold
        var action: BoxVMAction
        (state, action) = BoxVMLifecycle.next(state, .attach, now: 0)
        #expect(action == .boot)
        (state, action) = BoxVMLifecycle.next(state, .ready, now: 5)
        #expect(state == .warm(attached: 1))
        (state, action) = BoxVMLifecycle.next(state, .attach, now: 6)
        #expect(action == .reattach)
        #expect(state == .warm(attached: 2))
    }

    @Test func idleSleepsAfterTenMinutesAndWakesOnAttach() {
        var state = BoxVMWarmth.warm(attached: 1)
        var action: BoxVMAction
        (state, _) = BoxVMLifecycle.next(state, .detach, now: 100)
        #expect(state == .idle(since: 100))
        (state, action) = BoxVMLifecycle.next(state, .tick(now: 699), now: 699)
        #expect(action == .nothing)
        (state, action) = BoxVMLifecycle.next(state, .tick(now: 700), now: 700)
        #expect(action == .sleep)
        #expect(state == .sleeping(since: 700))
        (state, action) = BoxVMLifecycle.next(state, .attach, now: 800)
        #expect(action == .wake)
        (state, _) = BoxVMLifecycle.next(state, .ready, now: 801)
        #expect(state == .warm(attached: 1))
    }

    @Test func idleReattachIsInstantAndSleepingStopsAfterADay() {
        let (warm, action) = BoxVMLifecycle.next(.idle(since: 0), .attach, now: 30)
        #expect(action == .reattach)
        #expect(warm == .warm(attached: 1))
        let (cold, stop) = BoxVMLifecycle.next(.sleeping(since: 0), .tick(now: 86_400), now: 86_400)
        #expect(stop == .stop)
        #expect(cold == .cold)
    }

    @Test func aLostVMIsColdAndDetachOnlyIdlesWhenTheLastAgentLeaves() {
        #expect(BoxVMLifecycle.next(.warm(attached: 3), .lost, now: 0).state == .cold)
        #expect(BoxVMLifecycle.next(.warm(attached: 2), .detach, now: 9).state == .warm(attached: 1))
        #expect(BoxVMLifecycle.next(.booting(attached: 1), .detach, now: 1).state == .booting(attached: 0))
        #expect(BoxVMLifecycle.next(.booting(attached: 0), .ready, now: 2).state == .idle(since: 2))
    }

    @Test func secondAgentGetsItsOwnWorktree() {
        #expect(BoxAgentSeat.workingDirectory(projectPath: "/Users/me/app", agent: "claude", ordinal: 0) == "/Users/me/app")
        #expect(BoxAgentSeat.workingDirectory(projectPath: "/Users/me/app", agent: "codex", ordinal: 1) == "/rv/project/worktrees/codex-1")
        #expect(BoxAgentSeat.workingDirectory(projectPath: "/p", agent: "../x", ordinal: 1) == nil)
    }

    // MARK: ports (1.9)

    @Test func macToBoxIsOpenOnTheSamePort() {
        let grants = BoxPortGrants()
        #expect(grants.decide(3000, .macToBox, reserved: []) == .open)
        #expect(grants.decide(0, .macToBox, reserved: []) == .closed)
        #expect(grants.decide(70000, .macToBox, reserved: []) == .closed)
    }

    @Test func boxToMacAsksOncePerPortThenRemembers() {
        var grants = BoxPortGrants()
        #expect(grants.decide(5432, .boxToMac, reserved: []) == .ask)
        grants.record(5432, yes: true)
        #expect(grants.decide(5432, .boxToMac, reserved: []) == .open)
        #expect(grants.decide(6379, .boxToMac, reserved: []) == .ask)
        grants.record(6379, yes: false)
        #expect(grants.decide(6379, .boxToMac, reserved: []) == .closed)
        grants.record(6379, yes: true)
        #expect(grants.decide(6379, .boxToMac, reserved: []) == .open)
        #expect(grants.refused.isEmpty)
    }

    @Test func rvsOwnRelayPortsCannotBeClaimed() {
        var grants = BoxPortGrants()
        grants.record(8080, yes: true)
        #expect(grants.decide(8080, .boxToMac, reserved: [8080]) == .closed)
        #expect(grants.decide(8080, .macToBox, reserved: [8080]) == .closed)
    }

    @Test func grantsDropInvalidPortsAndPreferYes() {
        let grants = BoxPortGrants(allowed: [0, 22, 70000], refused: [22, 25])
        #expect(grants.allowed == [22])
        #expect(grants.refused == [25])
    }
}

@Suite("Box relay plan")
struct BoxRelayPlanTests {
    @Test func servicesFirstThenApprovedMacPorts() {
        var grants = BoxPortGrants()
        grants.record(6379, yes: true)
        grants.record(5432, yes: true)
        grants.record(3306, yes: false)
        #expect(BoxRelayPlan.ports(services: [41000, 41001], grants: grants) == .success([41000, 41001, 5432, 6379]))
    }

    @Test func duplicatesCollapseAndBoundsHold() {
        var grants = BoxPortGrants()
        grants.record(41000, yes: true)
        #expect(BoxRelayPlan.ports(services: [41000, 41000], grants: grants) == .success([41000]))
        #expect(BoxRelayPlan.ports(services: [0], grants: grants) == .failure(.invalidServicePort(0)))
        var many = BoxPortGrants()
        for port in 1...7 { many.record(port, yes: true) }
        #expect(BoxRelayPlan.ports(services: [9000, 9001], grants: many) == .failure(.tooManyPorts(9)))
        #expect(BoxRelayPlan.maxPorts == 8)
    }
}
