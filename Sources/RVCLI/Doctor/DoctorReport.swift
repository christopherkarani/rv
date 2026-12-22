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
import ArgumentParser
import RVIPC

/// `rv doctor --report`: a redacted bundle to send rv's makers. Versions,
/// rvd's timings, the hook miss counts and the latest rvd sample (macOS).
/// Never a command (the decision log is not read), a key, a file's
/// contents, or a home path other than rv's own (`~/.config/rv`,
/// `~/.local/bin`).
enum DoctorReport {
    struct Facts: Equatable {
        var written: Date
        var rvVersion: String
        var rvdVersion: String?
        var rvdState: String
        var system: String
        var timing: DoctorSpeedTiming?
        var notes: [HookMissNote]
        var instances: DoctorRvdInstances?
        /// The newest rvd sample's text, if one was kept.
        var sample: String?
    }

    /// The longest sample text the bundle keeps.
    static let sampleMaxBytes = 256 * 1024

    /// The bundle's text before redaction. Pure.
    static func text(_ facts: Facts, calendar: Calendar = Calendar(identifier: .gregorian)) -> String {
        var lines = ["rv doctor report", "written \(iso(facts.written))", ""]
        lines.append("rv        \(facts.rvVersion)")
        lines.append("rvd       \(facts.rvdState)" + (facts.rvdVersion.map { " · api \($0)" } ?? ""))
        lines.append("system    \(facts.system)")
        if let timing = facts.timing {
            var speed = timing.answeredLine
            if let median = timing.medianMs, let slowest = timing.slowestMs {
                speed += " · middle \(median) ms · slowest \(slowest) ms"
            }
            lines.append("speed     \(speed)\(timing.isSlow ? " · slow" : "")")
            lines.append("timings   " + timing.answeredMs.map(String.init).joined(separator: " ") + " (ms)")
        } else {
            lines.append("speed     not timed")
        }
        if let instances = facts.instances {
            lines.append("processes \(instances.pids.count) rvd" + (instances.staleSocket == nil ? "" : " · stale socket"))
        }
        lines.append("")
        lines.append("Hook stops rvd caused, last 7 days (time, agent, reason, wait):")
        if facts.notes.isEmpty { lines.append("  none") }
        var utc = calendar
        utc.timeZone = TimeZone(identifier: "UTC") ?? utc.timeZone
        var counts: [String: Int] = [:]
        for note in facts.notes {
            let day = iso(Date(timeIntervalSince1970: TimeInterval(note.at))).prefix(10)
            counts["\(day) \(note.reason)", default: 0] += 1
            lines.append("  \(iso(Date(timeIntervalSince1970: TimeInterval(note.at))))  \(note.agent)  \(note.reason)"
                + (note.waitedMs.map { "  \($0) ms" } ?? ""))
        }
        if counts.isEmpty == false {
            lines.append("")
            lines.append("Per day:")
            lines += counts.keys.sorted().map { "  \($0)  \(counts[$0] ?? 0)" }
        }
        if let sample = facts.sample {
            lines.append("")
            lines.append("rvd sample:")
            lines.append(String(decoding: Array(sample.utf8.prefix(sampleMaxBytes)), as: UTF8.self))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    // MARK: Redaction (pure)

    /// `text` with every home path but rv's own shown as `<home path>`,
    /// rv's own as `~/…`, other accounts' homes hidden too, and anything
    /// key-shaped as `<redacted>`.
    static func redact(_ text: String, home: String) -> String {
        var out = text
        let trimmedHome = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
        if trimmedHome.count > 1 {
            out = replace(in: out, pattern: NSRegularExpression.escapedPattern(for: trimmedHome) + #"(?![^/\s"':,;()<>\[\]])(/[^\s"':,;()<>\[\]]*)?"#) { match in
                let rest = String(match.dropFirst(trimmedHome.count))
                return ownPath(rest) ? "~" + rest : "<home path>"
            }
        }
        // Any other account's home.
        out = replace(in: out, pattern: #"/(?:Users|home)/[^/\s"':,;()<>\[\]]+(/[^\s"':,;()<>\[\]]*)?"#) { _ in "<home path>" }
        out = replace(in: out, pattern: #"(?i)\bbearer\s+\S+"#) { _ in "<redacted>" }
        for pattern in secretPatterns {
            out = replace(in: out, pattern: pattern) { _ in "<redacted>" }
        }
        return out
    }

    /// Paths under the home that are rv's own.
    static func ownPath(_ rest: String) -> Bool {
        for dir in ["/.config/rv", "/.local/share/rv", "/.cache/rv"] where rest == dir || rest.hasPrefix(dir + "/") {
            return true
        }
        let bin = "/.local/bin/"
        guard rest.hasPrefix(bin) else { return false }
        let name = rest.dropFirst(bin.count)
        return name == "rv" || name == "rvd" || (name.hasPrefix("rv-") && name.contains("/") == false)
    }

    static let secretPatterns = [
        #"\b(?:sk|pk|rk)-[A-Za-z0-9_\-]{16,}"#,
        #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"\bxox[abpr]-[A-Za-z0-9\-]{10,}"#,
        #"\bAIza[0-9A-Za-z_\-]{30,}"#,
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
        // Long opaque tokens: 32+ characters of a key alphabet with a digit.
        #"\b(?=[A-Za-z0-9+/_\-]*[0-9])(?=[A-Za-z0-9+/_\-]*[A-Za-z])[A-Za-z0-9+/_\-]{32,}={0,2}"#,
    ]

    private static func replace(in text: String, pattern: String, with make: (String) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            out += make(ns.substring(with: match.range))
            last = match.range.location + match.range.length
        }
        return out + ns.substring(from: last)
    }

    // MARK: Writing

    /// Writes the redacted bundle as `doctor-report-<stamp>.txt` (0600) in
    /// rv's state directory and returns its path.
    static func write(_ facts: Facts, home: String, stateDirectory: String) throws -> String {
        let text = redact(text(facts), home: home)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        try FileManager.default.createDirectory(
            atPath: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = stateDirectory + "/doctor-report-\(formatter.string(from: facts.written)).txt"
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Data(text.utf8))
        return path
    }

    /// The newest `rvd-sample-*.txt` in `stateDirectory`, if any.
    static func latestSample(stateDirectory: String) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: stateDirectory) else { return nil }
        guard let newest = names.filter({ $0.hasPrefix("rvd-sample-") && $0.hasSuffix(".txt") }).sorted().last
        else { return nil }
        let fd = open(stateDirectory + "/" + newest, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              let data = try? handle.read(upToCount: sampleMaxBytes)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `Linux 6.8.0 x86_64`.
    static func systemLine() -> String {
        var name = utsname()
        guard uname(&name) == 0 else { return "unknown" }
        func field<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        return "\(field(name.sysname)) \(field(name.release)) \(field(name.machine))"
    }
}

/// `rv doctor --report`, end to end: ask rvd, time it, read the notes and
/// the newest sample, write the bundle, print its path. Agents may run it:
/// it reports and fixes nothing.
enum DoctorReportRun {
    static func run(ctx: CommandContext) async throws {
        guard let home = ctx.home else { try ctx.failHomeMissing() }
        let client = ServiceClient.probing(home: home)
        let diagnostics = await client.diagnostics()
        let paths = OwnedPaths(home: home)
        var timing: DoctorSpeedTiming?
        var rvdState = "not answering"
        var rvdVersion: String?
        if case .xpc(let snapshot, _) = diagnostics {
            rvdState = "running"
            rvdVersion = snapshot.serviceSemver
            timing = await DoctorSpeedCheck.live(client: client)
        }
        let now = Date()
        let facts = DoctorReport.Facts(
            written: now,
            rvVersion: "\(CommandVocabulary.program) \(ProductVersion.semver)",
            rvdVersion: rvdVersion,
            rvdState: rvdState,
            system: DoctorReport.systemLine(),
            timing: timing,
            notes: HookMissNotes.read(
                url: HookMissNotes.url(configDirectory: URL(fileURLWithPath: paths.configDirectory)),
                now: Int64(now.timeIntervalSince1970)),
            instances: RvdInstanceProbe.live(home: home.rawValue).instances(),
            sample: DoctorReport.latestSample(stateDirectory: paths.configDirectory))
        do {
            let path = try DoctorReport.write(facts, home: home.rawValue, stateDirectory: paths.configDirectory)
            let ink = Ink(ctx.appearance.palette)
            try ctx.emit(
                stdout: ink.doneLine("Report saved \(ink.detail("· no commands, keys or file contents"))") + "\n"
                    + "  " + ink.command(path) + "\n",
                exitCode: 0)
        } catch let exit as ExitCode {
            throw exit
        } catch {
            try ctx.emit(stdout: "", stderr: CLIErrorLine.text("could not write the report", detail: ["\(error)"]), exitCode: 1)
        }
    }
}
