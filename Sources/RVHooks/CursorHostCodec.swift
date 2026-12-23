import Foundation
import RVDomain

/// Adapter wire for Cursor, not a host protocol.
public struct CursorHostCodec: HostCodec {
    /// The Cursor adapter host.
    public var host: HookHost { .cursor }

    /// Creates a Cursor adapter codec.
    public init() {}

    /// Guarded spellings; near-variants read as these (`HookWireName`).
    static let guardedEvents = ["beforeShellExecution", "preToolUse", "beforeReadFile"]
    static let guardedTools = ["Shell", "Bash", "Grep"] + HookWireName.fileTools

    /// Decodes adapter stdin into a classified outcome.
    public func decode(_ stdin: String) -> HookDecodeOutcome {
        guard let data = StrictHookJSON.screenedData(stdin),
              var envelope = try? JSONDecoder().decode(CursorEnvelope.self, from: data)
        else {
            return .malformed(.unreadable)
        }
        // Near-variant names read as the guarded spelling (`HookWireName`);
        // a blank event is no event, which classifies as a shell hook.
        if let event = envelope.hookEventName, HookWireName.key(event).isEmpty {
            envelope.hookEventName = nil
        }
        envelope.hookEventName = HookWireName.canonical(envelope.hookEventName, among: Self.guardedEvents)
        envelope.toolName = HookWireName.canonical(envelope.toolName, among: Self.guardedTools)
        let cwdText = firstNonEmpty(
            envelope.toolInput?.workingDirectory,
            envelope.cwd,
            envelope.workspaceRoots?.first
        )
        let cwd = cwdText.flatMap { WorkingDirectory(validating: $0) }
        let session = firstNonEmpty(
            envelope.conversationId,
            envelope.sessionId,
            envelope.generationId
        ).flatMap { SessionID(validating: $0) }
        switch classify(envelope) {
        case .foreign:
            return .foreign
        case .readFileEvent:
            guard let file = FileToolAction.make(toolName: "Read", filePath: envelope.filePath) else {
                return .malformed(.unreadable)
            }
            return HookRequest.decoded(
                host: .cursor,
                command: nil,
                cwd: cwd,
                session: session,
                file: file
            )
        case .search:
            // Nil means a cwd-wide benign search: nothing to gate.
            guard let file = ClaudeSearchTarget.action(
                toolName: "Grep",
                input: ClaudeSearchInput(
                    path: envelope.toolInput?.path,
                    glob: envelope.toolInput?.glob
                ),
                printing: SearchToolCall.printed(by: data, host: .cursor)
            ) else {
                return .foreign
            }
            return HookRequest.decoded(
                host: .cursor,
                command: nil,
                cwd: cwd,
                session: session,
                file: file
            )
        case .file:
            guard let file = FileToolAction.make(
                toolName: envelope.toolName,
                filePath: envelope.toolInput?.filePath,
                path: envelope.toolInput?.path,
                targetFile: envelope.toolInput?.targetFile,
                target: envelope.toolInput?.target
            ) else {
                // Classify already matched a File tool. Foreign would fail-open.
                return .malformed(.unreadable)
            }
            return HookRequest.decoded(
                host: .cursor,
                command: nil,
                cwd: cwd,
                session: session,
                file: file
            )
        case .shell:
            break
        }
        return HookRequest.decoded(
            host: .cursor,
            command: shellCommand(in: envelope),
            cwd: cwd,
            session: session
        )
    }

    /// Official Cursor honor path: `permission: allow` JSON + exit 0.
    /// Empty stdout + `failClosed: true` would block a harmless command.
    public func encodeAllow() -> HookWire {
        HookWire(stdout: hookPermissionAllowJSON(), exitCode: 0)
    }

    /// Cursor's prompt: `permission: ask`, exit 0.
    public func encodeNativeAsk(reason: String) -> HookWire? {
        let text = jsonQuoted(reason)
        return HookWire(
            stdout: "{\"permission\":\"ask\",\"user_message\":\(text),\"agent_message\":\(text)}\n",
            exitCode: 0
        )
    }

    /// Official Cursor honor path: `permission: deny` + messages + exit 0.
    /// Claude permission deny and Codex `decision: block` are not this wire.
    /// The presentation's reason renders as `user_message`; its agent text
    /// renders as `agent_message` (stop line on deny, ask-retry line on
    /// ask-denial).
    public func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        HookWire(
            stdout: hookPermissionDenyJSON(
                userMessage: presentation.personText,
                agentMessage: presentation.agentText
            ),
            exitCode: host.denyExitCode
        )
    }
}

private enum CursorEventClass {
    case shell
    case file
    case readFileEvent
    case search
    case foreign
}

private func classify(_ envelope: CursorEnvelope) -> CursorEventClass {
    guard let eventName = envelope.hookEventName, eventName.isEmpty == false else {
        return .shell
    }
    let event = CursorEventName(wireValue: eventName)
    if event == .beforeShellExecution {
        return .shell
    }
    if event == .beforeReadFile {
        return .readFileEvent
    }
    guard event == .preToolUse else {
        return .foreign
    }
    if envelope.toolName == "Grep" {
        return .search
    }
    switch CursorToolName(wireValue: envelope.toolName ?? "").strictMatch {
    case .shell:
        return .shell
    case .file:
        return .file
    case .foreign:
        return .foreign
    }
}

private func shellCommand(in envelope: CursorEnvelope) -> String? {
    if let eventName = envelope.hookEventName,
       CursorEventName(wireValue: eventName) == .preToolUse {
        return firstNonEmpty(envelope.toolInput?.command)
    }
    return firstNonEmpty(envelope.command, envelope.toolInput?.command)
}

private struct CursorEnvelope: Decodable {
    var hookEventName: String?
    var command: String?
    var cwd: String?
    var conversationId: String?
    var sessionId: String?
    var generationId: String?
    var toolName: String?
    var toolInput: CursorToolInput?
    var filePath: String?
    var workspaceRoots: [String]?

    enum CodingKeys: String, CodingKey {
        case hookEventName = "hook_event_name"
        case command
        case cwd
        case conversationId = "conversation_id"
        case sessionId = "session_id"
        case generationId = "generation_id"
        case toolName = "tool_name"
        case toolInput = "tool_input"
        case filePath = "file_path"
        case workspaceRoots = "workspace_roots"
    }
}

private struct CursorToolInput: Decodable {
    var command: String?
    var workingDirectory: String?
    var filePath: String?
    var path: String?
    var targetFile: String?
    var target: String?
    var glob: String?

    enum CodingKeys: String, CodingKey {
        case command
        case workingDirectory = "working_directory"
        case filePath = "file_path"
        case path
        case targetFile = "target_file"
        case target
        case glob
    }
}
