import Foundation
import Testing
@testable import RVIsolation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A box that closes while something still runs in its VM.
@Suite("Ending what runs in a box's VM")
struct BoxVMEndingTests {
    /// A process that has the lock of `project`'s VM until it ends.
    private struct Holder {
        let configuration = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-vm-ending-\(UUID().uuidString)")
        let project = "/rv-test/project"
        let layout: BoxProjectVMLayout
        let process = Process()

        init(seats: Int) throws {
            layout = try #require(BoxVMHomecoming.layout(configDirectory: configuration, workspace: project))
            try FileManager.default.createDirectory(atPath: layout.directory, withIntermediateDirectories: true)
            let lock = open(layout.lockFile, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            try #require(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["300"]
            process.terminationHandler = { _ in close(lock) }
            try BoxVMEndingTests.start(process)
            let roster = BoxSeatRoster(holderPID: process.processIdentifier, seats: (0..<seats).map {
                BoxSeatRoster.Seat(agent: "claude", ordinal: $0, branch: nil, detached: false)
            })
            try JSONEncoder().encode(roster).write(to: URL(fileURLWithPath: layout.seatRoster))
        }

        func end(limit: TimeInterval) -> Bool {
            BoxVMEnding.end(configDirectory: configuration, project: project, limit: limit)
        }

        func remove() {
            process.terminate()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: configuration)
        }
    }

    /// The threads tests run on block signals, and a child takes that over.
    static func start(_ process: Process) throws {
        var (term, before) = (sigset_t(), sigset_t())
        sigemptyset(&term)
        sigaddset(&term, SIGTERM)
        pthread_sigmask(SIG_UNBLOCK, &term, &before)
        defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
        try process.run()
    }

    @Test func itsHolderIsToldAndWaitedFor() throws {
        let holder = try Holder(seats: 2)
        defer { holder.remove() }
        #expect(holder.end(limit: 30))
        holder.process.waitUntilExit()
        #expect(holder.process.terminationReason == .uncaughtSignal && holder.process.terminationStatus == SIGTERM)
    }

    /// Its VM stops already, and is not cut short. On Linux the next box
    /// waits for it all the same.
    @Test func aHolderNobodyIsInIsLeftToStop() throws {
        let holder = try Holder(seats: 0)
        defer { holder.remove() }
        #if os(Linux)
        #expect(holder.end(limit: 0.2) == false)
        #else
        #expect(holder.end(limit: 0.2))
        #endif
        #expect(holder.process.isRunning && BoxVMEnding.isHeld(holder.layout))
    }

    @Test func withoutAVMThereIsNothingToWaitFor() {
        let nowhere = URL(fileURLWithPath: "/rv-test/none")
        #expect(BoxVMEnding.end(configDirectory: nowhere, project: "/rv-test/project", limit: 0))
        #expect(BoxVMEnding.end(configDirectory: nil, project: "/rv-test/project", limit: 0))
    }

    #if os(Linux)
    @Test func aCloseTakesWhatACommandLeftSoFar() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let helper = try StandInHelper(for: box, stays: true, work: "echo later > later")
        _ = try helper.launch().get()
        #expect(box.text("later") == nil)
        try box.supervisor.close().get()
        #expect(box.fixture.text("later") == "later\n" && box.fixture.copies.isEmpty)
        #expect(box.records.map(\.kind) == [.created, .runtimeStarted, .runtimeEnded, .closed])
        let layout = try box.layout()
        #expect(BoxVMEnding.isHeld(layout) == false)
        // The next box starts from the project for every name.
        #expect(BoxLandedSettle.claim(layout: layout))
    }

    /// The copy the owner gets has all of it, and the next box none.
    @Test func aRefusedCloseKeepsThatToo() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let helper = try StandInHelper(for: box, stays: true, work: "echo box > a; echo later > later")
        _ = try helper.launch().get()
        try box.fixture.write("a", "mine\n")
        guard case .failure(.publishRejected(let kept, _)) = box.supervisor.close() else {
            Issue.record("both sides changed the file, and one was lost")
            return
        }
        #expect(ProjectCopyFixture.text(kept + "/a") == "box\n" && ProjectCopyFixture.text(kept + "/later") == "later\n")
        #expect(box.fixture.text("a") == "mine\n" && box.fixture.text("later") == nil)
        #expect(BoxLandedSettle.claim(layout: try box.layout()))
    }

    /// Its commands go on in the VM, which the next box can't have.
    @Test func aBoxWhoseHostDiedKeepsThatToo() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let helper = try StandInHelper(for: box, stays: true, work: "echo later > later")
        try helper.hold()
        let copy = box.root
        box.supervisor.abandonForCrashSimulation()
        let next = try box.reopen()
        #expect(BoxVMEnding.isHeld(try box.layout()) == false)
        #expect(ProjectCopyFixture.text(copy.replacingOccurrences(of: "/copy-", with: "/kept-") + "/later") == "later\n")
        #expect(ProjectCopyFixture.text(next.protectedPath + "/later") == nil && box.fixture.text("later") == nil)
        #expect(BoxLandedSettle.claim(layout: try box.layout()))
        try next.close().get()
    }
    #endif
}
