import Foundation
import RVDomain

public struct ClaudeHostCodec: HostCodec {
    public var host: HookHost { .claude }

    public init() {}

    /// B4: house rules ride this event's `additionalContext`.
    static let sessionStartEvent = "SessionStart"

    /// Session-start context (`additionalContext`), exit 0.
    public func encodeHouseRules(_ text: String) -> HookWire {
        HookWire(stdout: sessionStartContextJSON(text), exitCode: 0)
    }

    /// Guarded spellings; near-variants read as these (`HookWireName`).
    static let guardedTools =
        ["Bash"] + HookWireName.fileTools + ["Grep", "Glob", "NotebookEdit", "MultiEdit"]

    public func decode(_ stdin: String) -> HookDecodeOutcome {
        guard let data = StrictHookJSON.screenedData(stdin),
              let envelope = try? JSONDecoder().decode(ClaudeEnvelope.self, from: data)
        else {
            return .malformed(.unreadable)
        }
        if HookWireName.isEvent(envelope.hookEventName, named: Self.sessionStartEvent) {
            return .sessionStart(cwd: envelope.cwd.flatMap { WorkingDirectory(validating: $0) })
        }
        guard HookWireName.isPreToolEvent(envelope.hookEventName, preToolEvent: "PreToolUse") else {
            return .foreign
        }
        let cwd = envelope.cwd.flatMap { WorkingDirectory(validating: $0) }
        let session = firstNonEmpty(envelope.sessionId).flatMap { SessionID(validating: $0) }
        let toolName = HookWireName.canonical(envelope.toolName, among: Self.guardedTools)
        if let toolName,
           ClaudeToolName(wireValue: toolName).strictMatch == .shell {
            return HookRequest.decoded(
                host: .claude,
                command: envelope.toolInput?.command,
                cwd: cwd,
                session: session,
                permissionMode: envelope.permissionMode
            )
        }
        if let file = FileToolAction.make(
            toolName: toolName,
            filePath: envelope.toolInput?.filePath,
            path: envelope.toolInput?.path,
            targetFile: envelope.toolInput?.targetFile,
            target: envelope.toolInput?.target
        ) {
            return HookRequest.decoded(
                host: .claude,
                command: nil,
                cwd: cwd,
                session: session,
                file: file
            )
        }
        if let search = ClaudeSearchTarget.action(
            toolName: toolName,
            input: envelope.toolInput?.searchInput ?? ClaudeSearchInput(),
            printing: toolName == "Grep" ? SearchToolCall.printed(by: data, host: .claude) : nil
        ) {
            return HookRequest.decoded(
                host: .claude,
                command: nil,
                cwd: cwd,
                session: session,
                file: search
            )
        }
        return .foreign
    }

    /// Claude Code's permission prompt: `permissionDecision: ask`, exit 0.
    /// In `dontAsk` mode Claude Code refuses it itself.
    public func encodeNativeAsk(reason: String) -> HookWire? {
        let text = jsonQuoted(reason)
        return HookWire(
            stdout: "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"ask\","
                + "\"permissionDecisionReason\":\(text)},\"systemMessage\":\(text)}\n",
            exitCode: 0
        )
    }

    /// Rich JSON (nested `permissionDecision` plus match fields) only
    /// when the presentation carries a matched rule; plain deny JSON
    /// otherwise (REQ-T4).
    public func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        if let matched = presentation.matched {
            return HookWire(
                stdout: claudeRichDenyJSON(
                    personText: presentation.personText,
                    agentText: presentation.agentText,
                    match: matched
                ),
                exitCode: host.denyExitCode
            )
        }
        return HookWire(
            stdout: claudeIndeterminateDenyJSON(
                personText: presentation.personText, agentText: presentation.agentText),
            exitCode: host.denyExitCode
        )
    }
}

private struct ClaudeEnvelope: Decodable {
    var hookEventName: String?
    var toolName: String?
    var toolInput: ClaudeToolInput?
    var cwd: String?
    var sessionId: String?
    var permissionMode: String?

    enum CodingKeys: String, CodingKey {
        case permissionMode = "permission_mode"
        case hookEventName = "hook_event_name"
        case toolName = "tool_name"
        case toolInput = "tool_input"
        case cwd
        case sessionId = "session_id"
    }
}

private struct ClaudeToolInput: Decodable {
    var command: String?
    var filePath: String?
    var path: String?
    var targetFile: String?
    var target: String?
    var notebookPath: String?
    var pattern: String?
    var glob: String?

    var searchInput: ClaudeSearchInput {
        ClaudeSearchInput(
            path: path,
            pattern: pattern,
            glob: glob,
            notebookPath: notebookPath,
            filePath: filePath
        )
    }

    enum CodingKeys: String, CodingKey {
        case notebookPath = "notebook_path"
        case pattern
        case glob
        case command
        case filePath = "file_path"
        case path
        case targetFile = "target_file"
        case target
    }
}
