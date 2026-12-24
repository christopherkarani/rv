import Foundation
import RVDomain

/// Adapter wire for Pi, not a host protocol: rv's Pi package
/// (`PiPackage`) sends `{toolName, input, cwd, sessionId, prompt}` for
/// `bash` and Pi's file tools. File tools carry only what rv judges:
/// `path` (resolved against the cwd), plus `glob` for `grep` and
/// `pattern` for `find`; content and edits never leave Pi.
public struct PiHostCodec: HostCodec {
    /// The Pi adapter host.
    public var host: HookHost { .pi }

    /// Creates a Pi adapter codec.
    public init() {}

    /// Guarded spellings; near-variants read as these (`HookWireName`).
    static let guardedTools = ["bash", "read", "write", "edit", "grep", "find", "ls"]

    /// Decodes adapter stdin into a classified outcome.
    public func decode(_ stdin: String) -> HookDecodeOutcome {
        guard let data = StrictHookJSON.screenedData(stdin),
              let envelope = try? JSONDecoder().decode(PiEnvelope.self, from: data)
        else {
            return .malformed(.unreadable)
        }
        guard let toolName = HookWireName.canonical(envelope.toolName, among: Self.guardedTools) else {
            return .foreign
        }
        let tool = PiToolName(wireValue: toolName)
        let cwd = envelope.cwd.flatMap { WorkingDirectory(validating: $0) }
        let session = firstNonEmpty(envelope.sessionId).flatMap { SessionID(validating: $0) }
        switch tool.strictMatch {
        case .shell:
            return HookRequest.decoded(
                host: .pi,
                command: envelope.input?.command,
                cwd: cwd,
                session: session,
                permissionMode: envelope.prompt
            )
        case .file:
            guard let file = Self.fileAction(
                tool, input: envelope.input ?? PiInput(),
                printing: tool == .grep ? SearchToolCall.printed(by: data, host: .pi) : nil)
            else {
                return .foreign
            }
            return HookRequest.decoded(
                host: .pi,
                command: nil,
                cwd: cwd,
                session: session,
                file: file,
                permissionMode: envelope.prompt
            )
        case .foreign:
            return .foreign
        }
    }

    /// Pi's ask, shown inline by rv's package (`ctx.ui.select`, Allow once
    /// / Stop): `decision: ask`, exit 0. Only sent when the package said it
    /// can ask (`AgentPrompt.piPromptUI`); with no screen it blocks anyway.
    public func encodeNativeAsk(reason: String) -> HookWire? {
        HookWire(
            stdout: "{\"decision\":\"ask\",\"reason\":\(jsonQuoted(reason))}\n",
            exitCode: 0
        )
    }

    public func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        encodeLeftoverDecisionDeny(presentation)
    }

    /// `read` / `write` / `edit` judge their path (missing or blank is an
    /// empty path, which denies). `grep` / `find` / `ls` read like Claude's
    /// `Grep` / `Glob`: their path, or a glob that names a secret; `grep`
    /// with what it prints too (`SearchToolCall`), and one with none of
    /// these is not gated (`ClaudeSearchTarget`).
    static func fileAction(_ tool: PiToolName, input: PiInput, printing search: ShellCommand?) -> FileToolAction? {
        switch tool {
        case .read, .write, .edit:
            return FileToolAction.make(toolName: tool.fileKind?.ledgerName, path: input.path)
        case .grep:
            return ClaudeSearchTarget.searchRead(path: input.path, glob: input.glob, printing: search)
        case .find:
            return ClaudeSearchTarget.searchRead(path: input.path, glob: input.pattern)
        case .ls:
            return ClaudeSearchTarget.searchRead(path: input.path, glob: nil)
        case .bash, .other:
            return nil
        }
    }
}

private struct PiEnvelope: Decodable {
    var toolName: String?
    var input: PiInput?
    var cwd: String?
    var sessionId: String?
    var prompt: String?
}

struct PiInput: Decodable {
    var command: String?
    var path: String?
    var pattern: String?
    var glob: String?
}
