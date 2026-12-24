import Foundation
import RVDomain

/// Adapter wire for OpenClaw, not a host protocol.
public struct OpenClawHostCodec: HostCodec {
    /// The OpenClaw adapter host.
    public var host: HookHost { .openclaw }

    /// Creates an OpenClaw adapter codec.
    public init() {}

    /// Guarded spellings; near-variants read as these (`HookWireName`).
    static let guardedTools = ["exec", "read", "write", "edit", "apply_patch"]

    /// Decodes adapter stdin into a classified outcome.
    public func decode(_ stdin: String) -> HookDecodeOutcome {
        guard let data = StrictHookJSON.screenedData(stdin),
              let envelope = try? JSONDecoder().decode(OpenClawEnvelope.self, from: data)
        else {
            return .malformed(.unreadable)
        }
        if let toolKind = envelope.toolKind,
           OpenClawToolKind(wireValue: toolKind).isExcludedCodeMode {
            return .foreign
        }
        guard let toolName = HookWireName.canonical(envelope.toolName, among: Self.guardedTools) else {
            return .foreign
        }
        let cwdText = firstNonEmpty(envelope.params?.workdir, envelope.cwd)
        let cwd = cwdText.flatMap { WorkingDirectory(validating: $0) }
        let session = firstNonEmpty(envelope.sessionId, envelope.sessionKey)
            .flatMap { SessionID(validating: $0) }
        let params = envelope.params ?? OpenClawParams()
        let tool = OpenClawToolName(wireValue: toolName)
        switch tool.strictMatch {
        case .shell:
            return HookRequest.decoded(host: .openclaw, command: params.launched, cwd: cwd, session: session)
        case .file(let kind):
            let files = tool == .applyPatch
                ? FileToolAction.patched(by: firstNonEmpty(params.input, params.patch) ?? "")
                : (firstNonEmpty(params.path, params.snakePath, params.camelPath).map(Self.opened) ?? [])
                    .compactMap { FileToolAction.make(toolName: kind.ledgerName, path: $0) }
            return HookRequest.files(host: .openclaw, files, cwd: cwd, session: session)
        case .foreign:
            return .foreign
        }
    }

    /// The names OpenClaw may open for `path`: as written, and as its own
    /// tools clean it up (the `@` of a mention, a stray `</arg_value>>` the
    /// model left behind, a `file://` link).
    private static func opened(_ path: String) -> [String] {
        var name = path
        if let tag = name.range(of: "</arg_value>>") { name = String(name[..<tag.lowerBound]) }
        if name.hasPrefix("@") { name.removeFirst() }
        if name.hasPrefix("file://") {
            let link = name.dropFirst("file://".count).drop { $0 != "/" }
            name = link.removingPercentEncoding ?? String(link)
        }
        return name == path ? [path] : [path, name]
    }

    public func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        encodeLeftoverDecisionDeny(presentation)
    }
}

private struct OpenClawEnvelope: Decodable {
    var toolName: String?
    var params: OpenClawParams?
    var cwd: String?
    var sessionId: String?
    var sessionKey: String?
    var toolKind: String?
}

private struct OpenClawParams: Decodable {
    var command: String?
    var workdir: String?
    var path: String?
    var snakePath: String?
    var camelPath: String?
    var input: String?
    var patch: String?
    var env: [String: String]?

    enum CodingKeys: String, CodingKey {
        case command, workdir, path, input, patch, env
        case snakePath = "file_path"
        case camelPath = "filePath"
    }

    /// The command with the environment the call gives it, which may change
    /// what it does (`CLAUDE_CODE_SIMPLE=1` with `claude -p x`).
    var launched: String? {
        guard let command, command.isEmpty == false, let env, env.isEmpty == false else { return command }
        let set = env.sorted { $0.key < $1.key }.map { "\($0.key)=\(ShellSyntax.quoted($0.value))" }
        return "export \(set.joined(separator: " ")); \(command)"
    }
}
