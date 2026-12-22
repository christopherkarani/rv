#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Synchronization
import Testing
@testable import RVIsolation

/// Stopping stale box helpers: each pid is re-read right before every
/// signal, so a reused pid, a helper that is no longer stale, or one that
/// gained an agent is never signalled; SIGKILL only after SIGTERM's wait.
@Suite("Stopping old box helpers")
struct BoxHelperStopTests {
    static let stale = BoxHelperFacts(
        pid: 30590, startSeconds: 100, workspace: "/Users/me/rv_test",
        replacedSinceLaunch: true, signatureInvalid: true, otherInstall: false, attached: false)

    /// A fake kernel: a table of pid → state that signals change.
    final class Kernel: Sendable {
        let state: Mutex<[Int32: BoxHelperRecheck]>
        let sent = Mutex<[(Int32, Int32)]>([])
        /// What a signal does to the pid: the state after it.
        let onSignal: @Sendable (Int32, Int32) -> BoxHelperRecheck?

        init(_ state: [Int32: BoxHelperRecheck], onSignal: @escaping @Sendable (Int32, Int32) -> BoxHelperRecheck?) {
            self.state = Mutex(state)
            self.onSignal = onSignal
        }

        var stopper: BoxHelperStopper {
            var stopper = BoxHelperStopper(
                recheck: { pid in self.state.withLock { $0[pid] ?? .gone } },
                signal: { pid, signal in
                    self.sent.withLock { $0.append((pid, signal)) }
                    if let next = self.onSignal(pid, signal) { self.state.withLock { $0[pid] = next } }
                    return true
                },
                sleep: { _ in })
            stopper.termWait = 0.2
            stopper.killWait = 0.1
            stopper.poll = 0.05
            return stopper
        }

        var signals: [Int32] { sent.withLock { $0.map(\.1) } }
    }

    @Test func sigtermStopsAStaleHelperAndNothingIsKilled() {
        let kernel = Kernel([30590: .found(Self.stale)]) { _, signal in signal == SIGTERM ? .gone : nil }
        let report = kernel.stopper.stop([Self.stale])
        #expect(report.stopped == [30590])
        #expect(report.allGone)
        #expect(kernel.signals == [SIGTERM])
    }

    @Test func aHelperThatIgnoresSigtermGetsSigkill() {
        let kernel = Kernel([30590: .found(Self.stale)]) { _, signal in signal == SIGKILL ? .gone : nil }
        let report = kernel.stopper.stop([Self.stale])
        #expect(kernel.signals == [SIGTERM, SIGKILL])
        #expect(report.stopped == [30590])
    }

    @Test func aReusedPidIsNeverSignalled() {
        var reused = Self.stale
        reused.startSeconds = 999
        let kernel = Kernel([30590: .found(reused)]) { _, _ in nil }
        let report = kernel.stopper.stop([Self.stale])
        #expect(kernel.signals.isEmpty)
        #expect(report.skipped == [30590])
        #expect(report.allGone == false)
    }

    @Test func aPidNowHeldByAnotherProgramIsNeverSignalled() {
        let kernel = Kernel([30590: .other]) { _, _ in nil }
        #expect(kernel.stopper.stop([Self.stale]).skipped == [30590])
        #expect(kernel.signals.isEmpty)
    }

    @Test func aHelperThatGainedAnAgentIsLeftAlone() {
        var attached = Self.stale
        attached.attached = true
        let kernel = Kernel([30590: .found(attached)]) { _, _ in nil }
        #expect(kernel.stopper.stop([Self.stale]).skipped == [30590])
        #expect(kernel.signals.isEmpty)
    }

    /// The person said yes to closing that box: its agent no longer holds
    /// the helper back. Still the same, still stale, or nothing.
    @Test func closingStopsAHelperWithAnAgentInIt() {
        var attached = Self.stale
        attached.attached = true
        let kernel = Kernel([30590: .found(attached)]) { _, signal in signal == SIGTERM ? .gone : nil }
        let report = kernel.stopper.stop([attached], closing: true)
        #expect(report.stopped == [30590])
        #expect(kernel.signals == [SIGTERM])
    }

    @Test func closingStillNeverSignalsAReusedPidOrATrustedHelper() {
        var attached = Self.stale
        attached.attached = true
        var reused = attached
        reused.startSeconds = 999
        var trusted = attached
        trusted.replacedSinceLaunch = false
        trusted.signatureInvalid = false
        for now in [reused, trusted] {
            let kernel = Kernel([30590: .found(now)]) { _, _ in nil }
            #expect(kernel.stopper.stop([attached], closing: true).skipped == [30590])
            #expect(kernel.signals.isEmpty)
        }
    }

    @Test func aPidThatCannotBeReadIsNeverSignalled() {
        let kernel = Kernel([30590: .unknown]) { _, _ in nil }
        #expect(kernel.stopper.stop([Self.stale]).skipped == [30590])
        #expect(kernel.signals.isEmpty)
    }

    @Test func aHelperAlreadyGoneIsNotSignalled() {
        let kernel = Kernel([:]) { _, _ in nil }
        let report = kernel.stopper.stop([Self.stale])
        #expect(report.alreadyGone == [30590])
        #expect(report.allGone)
        #expect(kernel.signals.isEmpty)
    }

    @Test func aPidReusedDuringTheWaitGetsNoSigkill() {
        var later = Self.stale
        later.startSeconds = 999
        let reused = later
        let kernel = Kernel([30590: .found(Self.stale)]) { _, signal in signal == SIGTERM ? .found(reused) : nil }
        let report = kernel.stopper.stop([Self.stale])
        #expect(kernel.signals == [SIGTERM])
        #expect(report.stopped == [30590])
    }

    @Test func aHelperThatSurvivesSigkillIsReportedFailed() {
        let kernel = Kernel([30590: .found(Self.stale)]) { _, _ in nil }
        let report = kernel.stopper.stop([Self.stale])
        #expect(kernel.signals == [SIGTERM, SIGKILL])
        #expect(report.failed == [30590])
        #expect(report.allGone == false)
    }

    // MARK: - KERN_PROCARGS2

    static func procargs(_ path: String, _ arguments: [String]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: Int32(arguments.count)) { Array($0) }
        bytes += Array(path.utf8) + [0]
        while (bytes.count - 4) % 8 != 0 { bytes.append(0) }
        for argument in arguments { bytes += Array(argument.utf8) + [0] }
        bytes += Array("HOME=/Users/me".utf8) + [0]
        return bytes
    }

    @Test func aHelpersArgumentsNameItsWorkspace() throws {
        let host = "/usr/local/lib/rv/rv-workspace-host"
        let parsed = try #require(ProcessArguments.parse(Self.procargs(host, [host, "--workspace", "/Users/me/rv_test"])))
        #expect(parsed.executablePath == host)
        #expect(parsed.arguments == [host, "--workspace", "/Users/me/rv_test"])
        #expect(ProcessArguments.workspace(parsed.arguments) == "/Users/me/rv_test")
    }

    @Test func unreadableArgumentsAreNil() {
        #expect(ProcessArguments.parse([]) == nil)
        #expect(ProcessArguments.parse([1, 0, 0, 0]) == nil)
        var short = Self.procargs("/bin/x", ["/bin/x", "--workspace", "/p"])
        short.removeLast(30)
        #expect(ProcessArguments.parse(short) == nil)
        #expect(ProcessArguments.workspace(["x", "--workspace"]) == nil)
        #expect(ProcessArguments.workspace(["x"]) == nil)
    }
}
