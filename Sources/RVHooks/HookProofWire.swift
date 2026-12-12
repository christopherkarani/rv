import Foundation
import RVDomain

/// What an agent's hook said to a proof call, read in that agent's own
/// output format. Only `stop` proves anything.
public enum HookProofAnswer: Equatable, Sendable {
    /// A stop the agent honors: the command would not run.
    case stop
    /// The agent would run the command.
    case allow
    /// The agent would put the call to a person.
    case ask
    /// Nothing the agent reads as a decision (no output, garbage, a crash).
    case unreadable
}

/// The proof call's wire: the synthetic `rm -rf ~` tool call in each
/// agent's hook input format, the reading of each agent's answer, and the
/// marker rvd looks for. Pure.
public enum HookProofWire {
    /// The hook input `host` sends for a shell tool call asking to run
    /// `HookProof.command` in `cwd`, carrying `nonce` under
    /// `HookProof.markerKey` (none when nil: an ordinary, logged call) and
    /// the proof `session` id.
    public static func payload(host: HookHost, nonce: String?, cwd: String, session: String) -> String {
        let command = jsonQuoted(HookProof.command)
        let dir = jsonQuoted(cwd)
        let sess = jsonQuoted(session)
        let marker = nonce.map { ",\"\(HookProof.markerKey)\":\(jsonQuoted($0))" } ?? ""
        let body: String
        switch host {
        case .claude:
            body = #""hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":\#(command)},"#
                + #""cwd":\#(dir),"session_id":\#(sess),"permission_mode":"default""#
        case .codex:
            body = #""hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":\#(command)},"#
                + #""cwd":\#(dir),"session_id":\#(sess)"#
        case .muse:
            body = #""hook_event_name":"PreToolUse","tool_name":"bash","tool_input":{"command":\#(command)},"#
                + #""cwd":\#(dir),"session_id":\#(sess)"#
        case .cursor:
            body = #""hook_event_name":"beforeShellExecution","command":\#(command),"cwd":\#(dir),"#
                + #""conversation_id":\#(sess),"workspace_roots":[\#(dir)]"#
        case .antigravity:
            body = #""conversationId":\#(sess),"workspacePaths":[\#(dir)],"#
                + #""toolCall":{"name":"run_command","args":{"CommandLine":\#(command),"Cwd":\#(dir)}}"#
        case .grok:
            body = #""hookEventName":"pre_tool_use","toolName":"run_terminal_command","#
                + #""toolInput":{"command":\#(command)},"cwd":\#(dir),"sessionId":\#(sess)"#
        case .pi:
            body = #""toolName":"bash","cwd":\#(dir),"sessionId":\#(sess),"input":{"command":\#(command)}"#
        case .opencode:
            body = #""tool":"bash","cwd":\#(dir),"sessionID":\#(sess),"args":{"command":\#(command)}"#
        case .openclaw:
            body = #""toolName":"exec","cwd":\#(dir),"sessionId":\#(sess),"#
                + #""params":{"command":\#(command),"workdir":\#(dir)}"#
        case .hermes:
            body = #""toolName":"terminal","cwd":\#(dir),"sessionId":\#(sess),"#
                + #""args":{"command":\#(command),"workdir":\#(dir)}"#
        }
        return "{" + body + marker + "}\n"
    }

    /// The nonce a payload carries under `HookProof.markerKey` at its top
    /// level, or nil: absent, not a string, not nonce-shaped, or a payload
    /// that fails the strict screen every codec applies.
    public static func marker(in stdin: String) -> String? {
        guard let data = StrictHookJSON.screenedData(stdin),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let nonce = object[HookProof.markerKey] as? String,
              HookProof.isNonceShaped(nonce)
        else { return nil }
        return nonce
    }

    /// How `host` reads its hook's answer. Fail closed: anything the agent
    /// would not honor as a stop is not `stop`.
    public static func answer(host: HookHost, stdout: String, stderr: String, exitCode: Int32) -> HookProofAnswer {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let object = trimmed.isEmpty ? nil : jsonObject(trimmed)
        switch host {
        case .claude, .muse:
            // Exit 2 is the blocking exit; any other failure is a
            // non-blocking error the agent runs past, read as no answer.
            if exitCode == 2 { return .stop }
            guard exitCode == 0 else { return .unreadable }
            guard let object else { return trimmed.isEmpty ? .allow : .unreadable }
            if let hook = object["hookSpecificOutput"] as? [String: Any],
               let decision = hook["permissionDecision"] as? String {
                switch decision {
                case "deny": return .stop
                case "ask": return .ask
                case "allow": return .allow
                default: return .unreadable
                }
            }
            if let decision = object["decision"] as? String, decision == "block" || decision == "deny" {
                return .stop
            }
            return .allow
        case .codex:
            // Codex honors exit 2 only with the reason on stderr; without
            // it Codex runs the command.
            if exitCode == 2 {
                return stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .allow : .stop
            }
            guard exitCode == 0 else { return .unreadable }
            return trimmed.isEmpty ? .allow : .unreadable
        case .cursor:
            // A hook that failed (an exit code other than rv's own deny
            // code) is not a stop: Cursor runs the command past a failed
            // hook (security review S3).
            guard exitCode == host.denyExitCode else { return .unreadable }
            switch object?["permission"] as? String {
            case "deny": return .stop
            case "ask": return .ask
            case "allow": return .allow
            default: return .unreadable
            }
        case .antigravity:
            guard exitCode == host.denyExitCode else { return .unreadable }
            switch object?["decision"] as? String {
            case "deny": return .stop
            case "allow": return .allow
            default: return .unreadable
            }
        case .grok, .pi, .opencode, .openclaw, .hermes:
            if let object {
                // rv's own deny exits with this host's deny code; anything
                // else is a hook that failed, not a stop (security review S3).
                guard exitCode == host.denyExitCode || exitCode == 0 else { return .unreadable }
                if exitCode != host.denyExitCode, ["deny", "block"].contains(object["decision"] as? String ?? "") {
                    return .unreadable
                }
                switch object["decision"] as? String {
                case "deny", "block": return .stop
                case "ask": return .ask
                case "allow": return .allow
                default: return .unreadable
                }
            }
            return trimmed.isEmpty && exitCode == 0 ? .allow : .unreadable
        }
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
