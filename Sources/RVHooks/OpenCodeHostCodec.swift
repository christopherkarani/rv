import Foundation
import RVDomain

/// Adapter wire for OpenCode, not a host protocol.
///
/// Shell calls arrive as `bash` / `session.shell` with `args.command`.
/// OpenCode 2's file tools (`read`, `write`, `edit`; `patch` split by the
/// plugin into one `write` / `edit` per file) arrive with `args.path`, and
/// `grep` / `glob` with `args.path` plus `args.include` / `args.pattern`.
/// They go through the same file door as Claude's Read / Edit / Write /
/// Grep / Glob, so rv's config dir and known secret files are judged alike.
public struct OpenCodeHostCodec: HostCodec {
    /// The OpenCode adapter host.
    public var host: HookHost { .opencode }

    /// Creates an OpenCode adapter codec.
    public init() {}

    /// Guarded spellings; near-variants read as these (`HookWireName`).
    static let guardedTools = ["bash", "session.shell"] + HookWireName.fileTools + ["Grep", "Glob"]

    /// Decodes adapter stdin into a classified outcome.
    public func decode(_ stdin: String) -> HookDecodeOutcome {
        guard let data = StrictHookJSON.screenedData(stdin),
              let envelope = try? JSONDecoder().decode(OpenCodeEnvelope.self, from: data)
        else {
            return .malformed(.unreadable)
        }
        let tool = HookWireName.canonical(envelope.tool, among: Self.guardedTools)
        let cwd = envelope.cwd.flatMap { WorkingDirectory(validating: $0) }
        let session = firstNonEmpty(envelope.sessionID, envelope.sessionId)
            .flatMap { SessionID(validating: $0) }
        if let tool, OpenCodeToolName(wireValue: tool).strictMatch == .shell {
            return HookRequest.decoded(
                host: .opencode,
                command: envelope.args?.command,
                cwd: cwd,
                session: session,
                permissionMode: envelope.prompt
            )
        }
        let args = envelope.args ?? OpenCodeArgs()
        if let file = FileToolAction.make(toolName: tool, filePath: args.filePath, path: args.path)
            ?? ClaudeSearchTarget.action(
                toolName: tool, input: args.searchInput,
                printing: tool == "Grep" ? SearchToolCall.printed(by: data, host: .opencode) : nil)
        {
            return HookRequest.decoded(host: .opencode, command: nil, cwd: cwd, session: session, file: file)
        }
        return .foreign
    }

    /// OpenCode 2's ask, put to the person by rv's plugin in OpenCode's own
    /// permission prompt: `decision: ask`, exit 0. rv sends it only when the
    /// plugin said it can ask (`AgentPrompt.opencodePromptUI`); OpenCode 1
    /// and a plugin with no prompt read it as a block.
    public func encodeNativeAsk(reason: String) -> HookWire? {
        HookWire(
            stdout: "{\"decision\":\"ask\",\"reason\":\(jsonQuoted(reason))}\n",
            exitCode: 0
        )
    }

    public func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        encodeLeftoverDecisionDeny(presentation)
    }
}

private struct OpenCodeEnvelope: Decodable {
    var tool: String?
    var args: OpenCodeArgs?
    var cwd: String?
    var sessionID: String?
    var sessionId: String?
    var prompt: String?
}

private struct OpenCodeArgs: Decodable {
    var command: String?
    var path: String?
    var filePath: String?
    var pattern: String?
    var include: String?

    /// `grep` filters files by `include`; `glob` matches `pattern`.
    var searchInput: ClaudeSearchInput {
        ClaudeSearchInput(path: path, pattern: pattern, glob: include)
    }
}
