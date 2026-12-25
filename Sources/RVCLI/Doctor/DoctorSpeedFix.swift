#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPresentation
import RVService
import RVTheme

/// The one-yes fix for a slow rvd, or for two rvds / a stale socket: stop
/// the extra rvds and remove the stale socket (cleanup only), restart rvd,
/// then time it again. A restart that leaves it slow ends as ✕ "Still slow
/// after a restart", never ✓; on macOS a 5 s `sample` of rvd is kept for
/// `rv doctor --report`. Nothing here turns a rule off or relaxes a hook.
struct DoctorSpeedFix {
    /// Stops processes and removes a stale socket.
    var instances: RvdInstanceProbe
    /// Restarts rvd; nil when it restarted, else what went wrong.
    var restart: () -> String?
    /// Times rvd again (`DoctorSpeedCheck.live`).
    var retime: () async -> DoctorSpeedTiming
    /// Keeps a 5 s sample of rvd `pid` at the path; nil off macOS.
    var sample: ((Int32, String) -> Bool)?
    /// rv's state directory (`~/.config/rv`).
    var stateDirectory: String
    var clock: () -> Date = Date.init

    /// The sample file name for `now`: `rvd-sample-20261211-201203.txt`.
    static func sampleName(now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "rvd-sample-\(formatter.string(from: now)).txt"
    }

    /// Runs `repair` and returns the lines it prints (stderr).
    func perform(_ repair: DoctorSpeedRepair, ink: Ink) async -> [String] {
        let clock = ContinuousClock()
        let started = clock.now
        var lines: [String] = []
        if case .cleanup(let stop, let socket) = repair {
            let (left, removedSocket) = instances.cleanup(stop: stop, socket: socket)
            let stopped = stop.count - left.count
            if stopped > 0 {
                lines.append(ink.doneLine(stopped == 1 ? "Stopped the extra rvd" : "Stopped \(stopped) extra rvds"))
            }
            if removedSocket {
                lines.append(ink.doneLine("Removed the stale socket"))
            } else if socket != nil, case .stale(let path) = instances.socket() {
                // Not removed and still stale (a new rvd may have taken it).
                lines.append("\(ink.stopped) The stale socket is still there")
                lines.append("  " + ink.detail("remove it by hand: ") + ink.command("rm \(ShellWord.quote(path))"))
            }
            for pid in left {
                lines.append("\(ink.stopped) rvd pid \(pid) is still running")
                lines.append("  " + ink.detail("stop it by hand: ") + ink.command("kill -9 \(pid)"))
            }
        }
        if let failure = restart() {
            lines.append("\(ink.stopped) rvd didn't restart \(ink.detail("· " + failure))")
            lines.append("    " + ink.command(DoctorRun.restartCommand))
            return lines
        }
        let timing = await retime()
        let seconds = DoctorSpeedCheck.milliseconds(started.duration(to: clock.now))
        lines += Self.resultLines(timing, seconds: Double(seconds) / 1000, ink: ink)
        if timing.isSlow, let sample, let pid = instances.instances()?.servingPid ?? instances.pids()?.first {
            let path = stateDirectory + "/" + Self.sampleName(now: self.clock())
            if sample(pid, path) {
                lines.append("  " + ink.detail("A 5 s sample of rvd is kept for the report."))
            }
        }
        if timing.isSlow {
            lines.append("  " + ink.hint("Send us a report:", command: "rv doctor --report"))
        }
        return lines
    }

    /// `✓ Restarted rvd · 20 of 20 answered under 50 ms [1.4s]`, or
    /// `✕ Still slow after a restart · …`.
    static func resultLines(_ timing: DoctorSpeedTiming, seconds: Double, ink: Ink) -> [String] {
        if timing.isSlow {
            var detail = timing.answeredLine
            if let median = timing.medianMs, let slowest = timing.slowestMs {
                detail += ", middle \(DoctorSpeedWords.duration(ms: median)), slowest \(DoctorSpeedWords.duration(ms: slowest))"
            }
            return ["\(ink.stopped) Still slow after a restart \(ink.detail("· " + detail + (Ink.worthTiming(seconds).map { " " + $0 } ?? "")))"]
        }
        return [ink.doneLine("Restarted rvd \(ink.detail("· " + timing.answeredLine))", seconds: seconds)]
    }

    static func live(home: String, client: ServiceClient) -> DoctorSpeedFix {
        DoctorSpeedFix(
            instances: RvdInstanceProbe.live(home: home),
            restart: {
                guard let env = SetupEnvironment.live() else { return "no home directory" }
                let outcome = ServiceRestart.run(env)
                guard outcome.exitCode == 0 else {
                    let why = outcome.stderr.split(separator: "\n").first.map(String.init) ?? "exit \(outcome.exitCode)"
                    return DisplayedText.field(why)
                }
                return nil
            },
            retime: {
                // A restarted rvd may take a moment to bind: wait for it once.
                _ = await client.verifyHookService(attempts: 3, retryDelayNanoseconds: 500_000_000)
                return await DoctorSpeedCheck.live(client: client)
            },
            sample: liveSampler,
            stateDirectory: home + "/.config/rv")
    }

    #if os(macOS)
    /// Unverified on macOS in this change: `/usr/bin/sample <pid> 5 -file <path>`.
    static let liveSampler: (@Sendable (Int32, String) -> Bool)? = { pid, path in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(pid), "5", "-file", path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        _ = chmod(path, 0o600)
        return true
    }
    #else
    static let liveSampler: (@Sendable (Int32, String) -> Bool)? = nil
    #endif
}
