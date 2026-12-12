import Foundation
import RVDomain

/// A hook-shaped request rv itself sends to time rvd (`rv doctor`'s speed
/// check). The marker only affects how rvd logs the call: rvd tags its
/// decision-log row `doctor` and leaves it off the live feed, and only when
/// the command is exactly `command`. It never reaches the evaluation, so
/// it cannot change a decision; an agent that forges it can only tag that
/// one harmless command, which is still logged.
public enum HookProbe: String, Sendable, Equatable, Codable {
    case doctor

    /// The one command a doctor probe evaluates: benign, and recognisable
    /// in any log that predates the tag.
    public static let command = "echo rv-doctor-speed-check"

    /// The log tag for a call that carried `probe` and evaluated `command`;
    /// nil for every other call. Pure.
    public static func logTag(probe: HookProbe?, command: String?) -> String? {
        guard probe == .doctor, command == Self.command else { return nil }
        return HookProbe.doctor.rawValue
    }

    /// Claude Code's PreToolUse stdin for `command`, cwd `/`.
    public static var claudeStdin: String {
        #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"\#(command)"},"cwd":"/","session_id":"rv-doctor"}"#
    }
}

public struct HookEvaluateParams: Sendable, Equatable, Codable {
    /// Closed host family. Unknown strings fail `init(from:)` with `dataCorrupted`.
    public var host: HookHost
    public var stdin: String
    /// Additive `rv.ipc.v1` field. Same implicit-hello rule as `EvaluateParams`.
    public var clientSemver: String?
    /// Additive: rv's own timing probe (`HookProbe`). Logging only; an
    /// unknown value decodes as nil.
    public var probe: HookProbe?

    public init(host: HookHost, stdin: String, clientSemver: String? = nil, probe: HookProbe? = nil) {
        self.host = host
        self.stdin = stdin
        self.clientSemver = clientSemver
        self.probe = probe
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = try container.decode(HookHost.self, forKey: .host)
        stdin = try container.decodeIfPresent(String.self, forKey: .stdin) ?? ""
        clientSemver = try container.decodeIfPresent(String.self, forKey: .clientSemver)
        probe = (try? container.decodeIfPresent(String.self, forKey: .probe)).flatMap(HookProbe.init(rawValue:))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(host, forKey: .host)
        try container.encode(stdin, forKey: .stdin)
        try container.encodeIfPresent(clientSemver, forKey: .clientSemver)
        try container.encodeIfPresent(probe, forKey: .probe)
    }

    private enum CodingKeys: String, CodingKey {
        case host
        case stdin
        case clientSemver
        case probe
    }
}

public struct HookEvaluateReply: Sendable, Equatable, Codable {
    public var stdout: String
    public var exitCode: Int32
    /// Additive `rv.ipc.v1` field. Empty is omitted on encode so existing
    /// golden frames stay byte-identical.
    public var stderr: String
    public let via: EvaluationPath
    /// Additive `rv.ipc.v1` field. Replies without it cannot prove major
    /// compatibility; both the Swift CLI and the C hook replay through a
    /// real in-process evaluation instead of trusting them.
    public var serviceSemver: String?

    public init(
        stdout: String,
        exitCode: Int32,
        stderr: String = "",
        serviceSemver: String? = ProtocolVersion.serviceSemver
    ) {
        self.stdout = stdout
        self.exitCode = exitCode
        self.stderr = stderr
        self.via = .service
        self.serviceSemver = serviceSemver
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stdout = try container.decode(String.self, forKey: .stdout)
        exitCode = try container.decode(Int32.self, forKey: .exitCode)
        let decodedVia = try container.decode(EvaluationPath.self, forKey: .via)
        guard decodedVia == .service else {
            throw DecodingError.dataCorruptedError(
                forKey: .via,
                in: container,
                debugDescription: "HookEvaluateReply.via must be \"xpc\""
            )
        }
        via = decodedVia
        serviceSemver = try container.decodeIfPresent(String.self, forKey: .serviceSemver)
        stderr = try container.decodeIfPresent(String.self, forKey: .stderr) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(stdout, forKey: .stdout)
        try container.encode(exitCode, forKey: .exitCode)
        try container.encodeIfPresent(stderr.isEmpty ? nil : stderr, forKey: .stderr)
        try container.encode(via, forKey: .via)
        try container.encodeIfPresent(serviceSemver, forKey: .serviceSemver)
    }

    private enum CodingKeys: String, CodingKey {
        case stdout
        case exitCode
        case stderr
        case via
        case serviceSemver
    }
}
