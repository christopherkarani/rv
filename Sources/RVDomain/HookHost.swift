public enum HookHost: String, Codable, Hashable, Sendable, CaseIterable {
    case grok
    /// Pi adapter wire, not a host protocol.
    case pi
    /// OpenCode adapter wire, not a host protocol.
    case opencode
    /// Claude Code settings-merge host.
    case claude
    /// OpenClaw plugin wire, not a host protocol.
    case openclaw
    /// Hermes plugin wire, not a host protocol.
    case hermes
    /// Codex hooks.json wire, not a host protocol.
    case codex
    /// Cursor hooks.json wire, not a host protocol.
    case cursor
    /// Antigravity hooks.json wire, not a host protocol.
    case antigravity
    /// Muse Code managed-hooks host.
    case muse

    /// Whether the agent has a tool that types into a program it started
    /// (Codex `write_stdin`, Hermes and OpenClaw `process`). No hook asks
    /// rv about what is typed. True of every agent not known to have none:
    /// Claude Code 2.1.357, Pi 1.9.1 and OpenCode 1.19.6 have none.
    public var typesIntoPrograms: Bool {
        switch self {
        case .claude, .pi, .opencode: false
        case .grok, .openclaw, .hermes, .codex, .cursor, .antigravity, .muse: true
        }
    }

    /// Setup/doctor slots. Claude is settings-merge, not an exclusive owned file.
    public static let setupSlotOrder: [HookHost] = [
        .grok, .pi, .opencode, .claude, .openclaw, .hermes, .codex, .cursor, .antigravity, .muse,
    ]
}

/// Agent-tag validation for the launch hook wire. The wire carries hook
/// protocol selection only: when it names a `HookHost`, hook protocol
/// applies, otherwise the tag selects nothing. Step 8 (F2): wire tags
/// never select credentials — selection is definition-derived only. The
/// 32-byte cap mirrors the control codec's hook budget so client-side
/// rejection matches the server exactly.
public enum AgentTagValidator {
    public static func isValid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 32 && value.utf8.allSatisfy {
            ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}
