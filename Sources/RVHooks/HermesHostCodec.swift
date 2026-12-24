import Foundation
import RVDomain

/// Adapter wire for Hermes, not a host protocol.
public struct HermesHostCodec: HostCodec {
    /// The Hermes adapter host.
    public var host: HookHost { .hermes }

    /// Creates a Hermes adapter codec.
    public init() {}

    /// Guarded spellings; near-variants read as these (`HookWireName`).
    static let guardedTools = ["terminal", "execute_code", "read_file", "write_file", "patch", "search_files"]

    /// Decodes adapter stdin into a classified outcome.
    public func decode(_ stdin: String) -> HookDecodeOutcome {
        guard let data = StrictHookJSON.screenedData(stdin),
              let envelope = try? JSONDecoder().decode(HermesEnvelope.self, from: data)
        else {
            return .malformed(.unreadable)
        }
        guard let toolName = HookWireName.canonical(envelope.toolName, among: Self.guardedTools) else {
            return .foreign
        }
        let cwdText = firstNonEmpty(envelope.args?.workdir, envelope.cwd)
        let cwd = cwdText.flatMap { WorkingDirectory(validating: $0) }
        // A task id is not a session: it may key a pending approval when
        // Hermes sent no session id, but never names one on a block row.
        let session = firstNonEmpty(envelope.sessionId).flatMap { SessionID(validating: $0) }
        let task = firstNonEmpty(envelope.taskId).flatMap { SessionID(validating: $0) }
        let args = envelope.args ?? HermesArgs()
        let tool = HermesToolName(wireValue: toolName)
        switch tool {
        case .terminal:
            return HookRequest.decoded(
                host: .hermes, command: args.command, cwd: cwd, session: session, approvalSession: task)
        case .executeCode:
            let script = args.code.map { "python3 -c \(ShellSyntax.quoted($0))" }
            return HookRequest.decoded(host: .hermes, command: script, cwd: cwd, session: session, approvalSession: task)
        case .patch:
            // One tool, two ways: `path` with the text to replace, or a
            // patch over many files. Both are judged when both are there.
            let named = [firstNonEmpty(args.path).flatMap { FileToolAction.make(toolName: "Edit", path: $0) }]
            return HookRequest.files(
                host: .hermes, named.compactMap(\.self) + FileToolAction.patched(by: args.patch ?? ""),
                cwd: cwd, session: session, approvalSession: task)
        case .readFile, .writeFile:
            return HookRequest.decoded(
                host: .hermes, command: nil, cwd: cwd, session: session, approvalSession: task,
                file: FileToolAction.make(toolName: tool.wireValue, path: args.path))
        case .searchFiles:
            // `pattern` names files only when `target` is `files`.
            let glob = args.target == "files" ? args.pattern : args.fileGlob
            guard let search = ClaudeSearchTarget.searchRead(
                path: args.path, glob: glob, printing: SearchToolCall.printed(by: data, host: .hermes))
            else { return .foreign }
            return HookRequest.decoded(
                host: .hermes, command: nil, cwd: cwd, session: session, approvalSession: task, file: search)
        case .other:
            return .foreign
        }
    }

    public func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        encodeLeftoverDecisionDeny(presentation)
    }
}

private struct HermesEnvelope: Decodable {
    var toolName: String?
    var args: HermesArgs?
    var cwd: String?
    var sessionId: String?
    var taskId: String?
}

private struct HermesArgs: Decodable {
    var command: String?
    var workdir: String?
    var code: String?
    var path: String?
    var patch: String?
    var pattern: String?
    var target: String?
    var fileGlob: String?

    enum CodingKeys: String, CodingKey {
        case command, workdir, code, path, patch, pattern, target
        case fileGlob = "file_glob"
    }
}
