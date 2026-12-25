import Foundation
import RVIsolation
import RVPresentation
import Testing

@testable import RVCLI

/// What `rv doctor` says of rv's box on Linux.
@Suite("rv doctor and the Linux box")
struct DoctorLinuxBoxTests {
    @Test("a machine that can't run a box says why, and the step that changes it")
    func blocked() throws {
        let check = try #require(DoctorMoreChecks.linuxBox(.init(
            blocked: "you may not open /dev/kvm", fix: "sudo usermod -aG kvm $USER", freeBytes: 1)))
        #expect(check.what == "This machine can't run rv's box")
        #expect(check.body == ["No box can start here: you may not open /dev/kvm."])
        #expect(check.fix == "sudo usermod -aG kvm $USER")
        #expect(check.tier == .you && check.action == nil)
        #expect(check.severity == .warn)
    }

    @Test("a machine with only the lighter box is told what it is, and what the full box needs")
    func lighter() throws {
        let check = try #require(DoctorMoreChecks.linuxBox(.init(
            blocked: "you may not open /dev/kvm", lighter: true, fix: "sudo usermod -aG kvm $USER", freeBytes: 1)))
        #expect(check.what == "This machine can't run rv's full box")
        #expect(check.body == [
            "The full box can't start here: you may not open /dev/kvm.",
            "A lighter box can, which shares this machine's kernel. rv asks you before each one.",
        ])
        #expect(check.fix == "sudo usermod -aG kvm $USER" && check.severity == .warn)
    }

    @Test("a machine nothing can change is only explained")
    func blockedForGood() throws {
        let check = try #require(DoctorMoreChecks.linuxBox(.init(blocked: "no Landlock")))
        #expect(check.tier == .info && check.fix == nil)
    }

    @Test("low disk is said only where a box can start")
    func disk() throws {
        #expect(DoctorMoreChecks.linuxBox(.init(freeBytes: 50_000_000_000)) == nil)
        #expect(DoctorMoreChecks.linuxBox(.init()) == nil)
        let low = try #require(DoctorMoreChecks.linuxBox(.init(freeBytes: 6_200_000_000)))
        #expect(low.what == "This machine is low on disk for a box")
        #expect(low.body == ["6.2 GB is free; a box needs 10 GB."])
        #expect(low.action == nil)
    }

    @Test("a missing image is offered in Linux's own words")
    func image() throws {
        let check = try #require(DoctorMoreChecks.agentImage(
            .init(version: "2026.12.2", reference: "r:1", published: true, ready: false), on: .linux))
        #expect(check.what == "The agent image for this rv isn't on this machine")
        #expect(check.action == .prepareAgentImage(reference: "r:1", version: "2026.12.2"))
        let unpublished = try #require(DoctorMoreChecks.agentImage(
            .init(version: "2026.12.2", reference: "r:1", published: false, ready: false), on: .linux))
        #expect(unpublished.fix?.hasPrefix("Packages/rv-microvm/image/build-linux.sh /tmp/") == true)
    }

    #if os(Linux)
    private static func facts(_ kvm: LinuxHostFacts.KVM) -> LinuxHostFacts {
        LinuxHostFacts(
            kvm: kvm, microVMHelper: "/opt/rv/rv-microvm", landlockABI: 7, socketFilter: true, kernelRelease: "6.18.0",
            userNamespaces: .available)
    }

    @Test("the reason and the fix are the ones rv box gives")
    func probe() {
        #expect(DoctorMoreProbes.linuxBox(Self.facts(.usable), free: 7, lighter: true) == .init(freeBytes: 7))
        let blocked = DoctorMoreProbes.linuxBox(Self.facts(.notPermitted), free: nil, lighter: false)
        #expect(blocked.lighter == false)
        #expect(DoctorMoreProbes.linuxBox(Self.facts(.notPermitted), free: nil, lighter: true).lighter)
        var root = Self.facts(.notPermitted)
        root.root = true
        #expect(DoctorMoreProbes.linuxBox(root, free: nil, lighter: true).lighter == false)
        #expect(blocked.blocked == "it runs in a virtual machine of its own, and you may not open /dev/kvm")
        #expect(blocked.fix?.hasPrefix("sudo usermod -aG kvm $USER") == true)
    }

    @Test("the wall is the one a box gets, and none where no box starts")
    func wall() {
        #expect(DoctorEnvironment.box(Self.facts(.usable), open: true, lighter: true)
            == DoctorBoxView(wall: "firecracker", line: "Firecracker micro-VM (KVM)"))
        let none = DoctorBoxView(
            wall: "none",
            line: "no box can start here: it runs in a virtual machine of its own, and this machine has no KVM")
        #expect(DoctorEnvironment.box(Self.facts(.absent), open: true, lighter: false) == none)
        #expect(DoctorEnvironment.box(Self.facts(.absent), open: true, lighter: true) == DoctorBoxView(
            wall: "agent-cage",
            line: "a lighter box, when you say yes to it · no full box: it runs in a virtual machine of its own, "
                + "and this machine has no KVM"))
        var root = Self.facts(.absent)
        root.root = true
        #expect(DoctorEnvironment.box(root, open: true, lighter: true) == none)
        #expect(DoctorEnvironment.box(Self.facts(.usable), open: false, lighter: false).line
            == "rv box isn't on Linux yet · this machine: Firecracker micro-VM (KVM)")
    }

    @Test("a kept copy is listed by its project; an unfinished run speaks for its own copy")
    func leftovers() throws {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let boxes = "/home/c/.config/rv/boxes"
        let run = WorkspaceLeftover(
            project: "/home/c/site", workspace: UUID(), lastEvent: "opened", recordedAt: now, attachment: .staleEndpoint)
        let view = DoctorEnvironment.leftovers(
            [run],
            copies: [
                ProjectCopyLeft(path: boxes + "/1/copy-a", project: "/home/c/site"),
                ProjectCopyLeft(path: boxes + "/1/kept-b", project: "/home/c/site"),
                ProjectCopyLeft(path: boxes + "/2/copy-c", project: nil),
            ], runsKnown: true, home: "/home/c", now: now)
        guard case .summary(let summary) = view else {
            Issue.record("Linux has leftovers of its own")
            return
        }
        #expect(summary.unfinished == [DoctorUnfinishedRun(place: "site", path: "~/site")])
        #expect(summary.copies == [
            DoctorKeptCopy(path: "~/.config/rv/boxes/1/kept-b", place: "site"),
            DoctorKeptCopy(path: "~/.config/rv/boxes/2/copy-c", place: nil),
        ])
        #expect(summary.isEmpty == false)
        #expect(summary.runsKnown)
    }
    #endif
}
