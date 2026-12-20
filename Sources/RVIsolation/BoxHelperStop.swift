#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// A fresh look at one pid, right before rv signals it.
public enum BoxHelperRecheck: Equatable, Sendable {
    /// No such process any more.
    case gone
    /// The process could not be read: rv does not signal it.
    case unknown
    /// The pid is a box helper now, as read now.
    case found(BoxHelperFacts)
    /// The pid is alive but is not a box helper (a reused pid).
    case other
}

/// What one stop did with each helper it was given.
public struct BoxHelperStopReport: Equatable, Sendable {
    /// Signalled, and confirmed gone.
    public var stopped: [Int32] = []
    /// Already gone before rv signalled it.
    public var alreadyGone: [Int32] = []
    /// Not signalled: the pid is another process now, it is no longer a
    /// stale helper with nothing attached, or it could not be re-read.
    public var skipped: [Int32] = []
    /// Signalled, and still running after SIGKILL's wait.
    public var failed: [Int32] = []

    public init() {}

    /// Every helper it was given is gone.
    public var allGone: Bool { skipped.isEmpty && failed.isEmpty }
}

/// Stops stale box helpers: SIGTERM, a short wait, SIGKILL only if one
/// is still alive. Each pid is re-read right before every signal and is
/// signalled only while it is still the same stale, unattached helper
/// (pid and start time), so a pid reused in between is never touched.
/// Files are never deleted: a helper that ends on SIGTERM drops its lock,
/// and the next start recovers its box from the saved work.
///
/// The kernel reads and signals are closures, so every decision runs in
/// tests on any platform.
public struct BoxHelperStopper: Sendable {
    public var recheck: @Sendable (Int32) -> BoxHelperRecheck
    /// `kill(pid, signal) == 0`.
    public var signal: @Sendable (Int32, Int32) -> Bool
    public var sleep: @Sendable (Double) -> Void
    /// How long SIGTERM gets before SIGKILL, and SIGKILL before giving up.
    public var termWait: Double = 3
    public var killWait: Double = 1
    public var poll: Double = 0.05

    public init(
        recheck: @escaping @Sendable (Int32) -> BoxHelperRecheck,
        signal: @escaping @Sendable (Int32, Int32) -> Bool,
        sleep: @escaping @Sendable (Double) -> Void
    ) {
        self.recheck = recheck
        self.signal = signal
        self.sleep = sleep
    }

    /// Whether `now` may be signalled as `target`: the same process, still
    /// stale, still with nothing attached. `closing`: the person said yes
    /// to closing that helper's box, so an agent in it no longer holds it
    /// back; the same process and still stale are still required.
    public static func mayStop(_ now: BoxHelperFacts, as target: BoxHelperFacts, closing: Bool = false) -> Bool {
        now.isSameProcess(as: target) && (closing ? now.verdict.isStale : now.isBatchStoppable)
    }

    /// `closing`: the person said yes to closing these helpers' boxes
    /// (`rv doctor`'s fix), so an attached agent no longer holds one back.
    public func stop(_ targets: [BoxHelperFacts], closing: Bool = false) -> BoxHelperStopReport {
        stop(targets, when: { Self.mayStop($0, as: $1, closing: closing) })
    }

    /// Whether `now` may be signalled as `target` for `rv box close`: the
    /// same process, with nothing attached, current or not. The person
    /// picked this box's helper by its folder.
    public static func mayClose(_ now: BoxHelperFacts, as target: BoxHelperFacts) -> Bool {
        now.isSameProcess(as: target) && now.attached == false
    }

    /// `stop`, with `rule` deciding whether a helper, as read right before
    /// its SIGTERM, may still be signalled.
    public func stop(
        _ targets: [BoxHelperFacts], when rule: (BoxHelperFacts, BoxHelperFacts) -> Bool
    ) -> BoxHelperStopReport {
        var report = BoxHelperStopReport()
        var signalled: [BoxHelperFacts] = []
        for target in targets {
            switch recheck(target.pid) {
            case .gone:
                report.alreadyGone.append(target.pid)
            case .found(let now) where rule(now, target):
                if signal(target.pid, SIGTERM) {
                    signalled.append(target)
                } else if case .gone = recheck(target.pid) {
                    report.alreadyGone.append(target.pid)
                } else {
                    report.failed.append(target.pid)
                }
            case .found, .other, .unknown:
                report.skipped.append(target.pid)
            }
        }
        var alive = waitGone(signalled, seconds: termWait, report: &report)
        if alive.isEmpty == false {
            var killed: [BoxHelperFacts] = []
            for target in alive {
                // Still the same process? Then SIGKILL; anything else is
                // a pid that ended and was reused while rv waited.
                switch recheck(target.pid) {
                case .found(let now) where now.isSameProcess(as: target):
                    if signal(target.pid, SIGKILL) { killed.append(target) } else { report.failed.append(target.pid) }
                case .gone, .other:
                    report.stopped.append(target.pid)
                case .found, .unknown:
                    report.failed.append(target.pid)
                }
            }
            alive = waitGone(killed, seconds: killWait, report: &report)
            report.failed += alive.map(\.pid)
        }
        return report
    }

    /// Waits until each target is gone (or its pid holds another process),
    /// up to `seconds`; returns the ones still running as themselves.
    private func waitGone(
        _ targets: [BoxHelperFacts], seconds: Double, report: inout BoxHelperStopReport
    ) -> [BoxHelperFacts] {
        var waiting = targets
        var waited = 0.0
        while waiting.isEmpty == false {
            waiting = waiting.filter { target in
                switch recheck(target.pid) {
                case .found(let now) where now.isSameProcess(as: target): return true
                case .unknown: return true
                case .gone, .other, .found:
                    report.stopped.append(target.pid)
                    return false
                }
            }
            if waiting.isEmpty || waited >= seconds { break }
            sleep(poll)
            waited += poll
        }
        return waiting
    }
}

/// `KERN_PROCARGS2` bytes: a native-endian Int32 argc, the exec path and
/// its NUL, NUL padding up to the next 8-byte boundary after the argc word
/// (measured on macOS 27, `rv-mcp-probe`), then argc NUL-terminated
/// arguments (argv[0] first), then the environment, which this never
/// reads. Anything else is a failed read.
public enum ProcessArguments {
    public struct Parsed: Equatable, Sendable {
        public var executablePath: String
        public var arguments: [String]
    }

    public static func parse(_ bytes: [UInt8]) -> Parsed? {
        guard bytes.count >= 4 else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: Int32.self) }
        guard argc > 0, argc < 4096 else { return nil }
        var index = 4
        func string() -> String? {
            guard index < bytes.count, let end = bytes[index...].firstIndex(of: 0) else { return nil }
            let text = String(decoding: bytes[index..<end], as: UTF8.self)
            index = end + 1
            return text
        }
        guard let path = string(), path.isEmpty == false else { return nil }
        let arguments = 4 + (index - 4 + 7) / 8 * 8
        guard arguments <= bytes.count, bytes[index..<arguments].allSatisfy({ $0 == 0 }) else { return nil }
        index = arguments
        var argv: [String] = []
        for _ in 0..<argc {
            guard let argument = string() else { return nil }
            argv.append(argument)
        }
        return Parsed(executablePath: path, arguments: argv)
    }

    /// The value after `--workspace` in a helper's own argv
    /// (`rv-workspace-host --workspace <path>`).
    public static func workspace(_ arguments: [String]) -> String? {
        guard let flag = arguments.firstIndex(of: "--workspace"), flag + 1 < arguments.count else { return nil }
        let value = arguments[flag + 1]
        return value.isEmpty ? nil : value
    }
}
