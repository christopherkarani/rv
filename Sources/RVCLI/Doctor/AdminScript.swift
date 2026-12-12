import Foundation
import RVDomain
import RVPresentation

/// Every admin step doctor runs, as ONE privileged step behind one
/// password prompt (guardrail 7): a `/bin/sh` command line built here,
/// handed to `osascript … do shell script … with administrator
/// privileges`. Every value in it is single-quoted by `quote`, and the
/// whole line is escaped once more as an AppleScript string; the manifest
/// travels as base64, so no byte of it reaches the shell unquoted.
enum AdminScript {
    static let manifestPath = DoctorInstallChecks.trustManifestPath
    static let manifestDirectory = "/Library/Application Support/RV"

    /// A value no step may carry: NUL ends a C string early, and a line
    /// break could end a command.
    static func acceptable(_ value: String) -> Bool {
        value.contains("\0") == false && value.contains("\n") == false && value.contains("\r") == false
    }

    /// Always single-quoted, `'` written as `'\''`: nothing inside is
    /// special to `/bin/sh`.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// An AppleScript string literal: `\` and `"` escaped.
    static func appleScriptString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// The commands for a re-pin, in order: the manifest is the one doctor
    /// read; each binary is still Developer ID signed by the team, checked
    /// by codesign as root right before the write; the new manifest is
    /// written to a temporary file beside it, made root-owned 0644 with no ACL, and
    /// renamed over the old one (atomic). Nil when a value can't be carried.
    static func repinCommands(_ repin: DoctorRepin) -> [String]? {
        let values = [repin.team, repin.previousSHA256] + repin.binaries.flatMap { [$0.path, $0.identifier] }
        guard values.allSatisfy(acceptable), repin.previousSHA256.allSatisfy(\.isHexDigit),
              repin.previousSHA256.count == 64, repin.binaries.isEmpty == false
        else { return nil }
        let manifest = quote(manifestPath)
        var commands = [
            "[ \"$(/usr/bin/shasum -a 256 < \(manifest) | /usr/bin/cut -d ' ' -f 1)\" = \(quote(repin.previousSHA256.lowercased())) ] "
                + "|| { echo 'rv: the trust file changed since rv doctor read it; nothing was written' >&2; exit 3; }",
        ]
        for binary in repin.binaries {
            let requirement = "=" + TrustRepinRule.requirement(identifier: binary.identifier, team: repin.team)
            commands.append(
                "/usr/bin/codesign --verify --strict -R \(quote(requirement)) \(quote(binary.path)) "
                    + "|| { echo \(quote("rv: \(binary.path) is no longer signed by team \(repin.team); nothing was written")) >&2; exit 4; }")
        }
        let encoded = Data(repin.manifest.utf8).base64EncodedString()
        commands += [
            "t=\"$(/usr/bin/mktemp \(quote(manifestDirectory + "/.peer-trust.XXXXXX")))\"",
            "trap '/bin/rm -f \"$t\"' EXIT",
            "/usr/bin/printf '%s' \(quote(encoded)) | /usr/bin/base64 -D > \"$t\"",
            "/usr/sbin/chown root:wheel \"$t\"",
            "/bin/chmod -N \"$t\"",
            "/bin/chmod 0644 \"$t\"",
            "/bin/mv -f \"$t\" \(manifest)",
        ]
        return commands
    }

    /// One `/bin/sh` line: a fixed PATH and umask, then every step; the
    /// first that fails stops the rest.
    static func shellLine(_ commands: [String]) -> String {
        (["set -eu", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "export PATH", "umask 022", "cd /"] + commands)
            .joined(separator: "; ")
    }

    /// The one AppleScript `osascript` runs.
    static func appleScript(_ commands: [String], prompt: String) -> String {
        "do shell script \(appleScriptString(shellLine(commands))) with prompt \(appleScriptString(prompt)) "
            + "with administrator privileges"
    }

    /// The commands of every admin action, nil when one can't be built.
    static func commands(_ actions: [DoctorCheckAction]) -> [String]? {
        var commands: [String] = []
        for action in actions {
            guard case .repin(let repin) = action, let steps = repinCommands(repin) else { return nil }
            commands += steps
        }
        return commands.isEmpty ? nil : commands
    }

    enum Outcome: Equatable {
        case done
        case cancelled
        case failed(String)
    }

    /// Runs `script` with `/usr/bin/osascript` (macOS). The prompt waits
    /// on the person; ten minutes ends it.
    static func run(_ script: String) -> Outcome {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        do { try process.run() } catch { return .failed("osascript could not start: \(error.localizedDescription)") }
        let deadline = Date().addingTimeInterval(600)
        while process.isRunning, Date() < deadline { usleep(100_000) }
        if process.isRunning {
            process.terminate()
            return .failed("the password prompt timed out")
        }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus != 0 else { return .done }
        if text.contains("-128") { return .cancelled }
        return .failed(DisplayedText.field(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #else
        return .failed("admin fixes run on macOS only")
        #endif
    }
}
