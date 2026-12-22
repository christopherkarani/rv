import Foundation

/// The end-of-turn hooks that record a box turn for `rv undo`
/// (``BoxTurnVerb``), laid over the box home every launch like the other
/// rv-owned settings:
///
/// - Claude Code: a `Stop` hook (after every turn), a `SessionStart` hook
///   and a `UserPromptSubmit` hook (the turn began: busy, for `rv term`)
///   in `~/.claude/settings.json`, beside the user's own hooks.
/// - Codex: `notify`, which Codex runs after every turn
///   (`agent-turn-complete`, a JSON argument rv ignores). It replaces a
///   copied `notify`: that one names a Mac program, which can't run in
///   the box. Codex has no hook when a turn begins: its busy or idle
///   state comes from checkpoints alone.
/// - Pi: no hook config at all. rv's package in the box runs the two
///   commands named in its `rv-context.json` (``BoxPiHome``) on
///   `agent_end` and `session_start`.
/// - Antigravity: no end-of-turn hook rv can rely on. The holder records
///   a checkpoint when every session starts, so `rv undo` takes agy back
///   to where the session began, in one step.
enum BoxTurnHooks {
    static func files(_ agent: BoxAgentLogin, over home: BoxHomeStagingPlan, review: Bool = false) -> [BoxHomeFile] {
        switch agent {
        case .claude:
            let path = ".claude/settings.json"
            let settings = home.file(path).flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] } ?? [:]
            return BoxHomeStaging.json(claude(settings, review: review)).map { [BoxHomeFile(path: path, contents: $0)] } ?? []
        case .codex:
            let text = home.file(CodexConfigFile.path).map { String(decoding: $0.contents, as: UTF8.self) } ?? ""
            return [BoxHomeFile(path: CodexConfigFile.path, contents: Data(codex(text).utf8))]
        case .agy, .opencode, .pi:
            // OpenCode's and Pi's hooks travel in their package's context.
            return []
        }
    }

    /// `settings` with rv's Stop, SessionStart and UserPromptSubmit hooks,
    /// each once, and with `review` rv's review hooks (``BoxCodeReview``). The
    /// box home's settings are staged fresh from the Mac's every launch, so
    /// a box started with review off carries none.
    static func claude(_ settings: [String: Any], review: Bool = false) -> [String: Any] {
        var settings = settings
        var events = settings["hooks"] as? [String: Any] ?? [:]
        var hooks = [
            ("Stop", BoxTurnVerb.hookCommand, 120), ("SessionStart", BoxTurnVerb.startHookCommand, 120),
            ("UserPromptSubmit", BoxTurnVerb.busyHookCommand, 10),
        ]
        if review {
            hooks += [
                ("Stop", BoxCodeReview.stopHookCommand, BoxCodeReview.stopTimeout),
                ("SessionStart", BoxCodeReview.startHookCommand, BoxCodeReview.startTimeout),
            ]
        }
        for (event, command, timeout) in hooks {
            var groups = events[event] as? [[String: Any]] ?? []
            let present = groups.contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { $0["command"] as? String == command }
            }
            if present == false {
                groups.append(["hooks": [["type": "command", "command": command, "timeout": timeout] as [String: Any]]])
            }
            events[event] = groups
        }
        settings["hooks"] = events
        return settings
    }

    /// Codex's `notify` line: the hook through `sh -c`, so the JSON Codex
    /// appends lands in `$0` and an older image without the script is quiet.
    static var codexNotifyLine: String {
        "notify = [" + ["/bin/sh", "-c", BoxTurnVerb.hookCommand].map(CodexConfigFile.tomlString).joined(separator: ", ") + "]"
    }

    /// `text` with rv's `notify` as its first line. A top-level `notify`
    /// (one line, or an array over several) is dropped first: TOML refuses
    /// a key set twice. A `notify` inside a table is another key; it stays.
    /// A table starts only at a `[` line outside any value: a line of a
    /// multi-line array that opens with `[` is part of that array.
    static func codex(_ text: String) -> String {
        var kept: [String] = []
        var inTable = false
        var depth = 0
        var dropping = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if depth > 0 {
                depth += bracketDepth(trimmed)
                if dropping == false { kept.append(line) }
                if depth <= 0 { (depth, dropping) = (0, false) }
                continue
            }
            if trimmed.hasPrefix("[") {
                inTable = true
            } else if let key = CodexConfigFile.tomlKey(trimmed) {
                depth = max(0, bracketDepth(String(trimmed.drop { $0 != "=" }.dropFirst())))
                dropping = inTable == false && key == "notify"
                if dropping {
                    if depth == 0 { dropping = false }
                    continue
                }
            }
            kept.append(line)
        }
        while kept.first?.isEmpty == true { kept.removeFirst() }
        let joined = ([codexNotifyLine] + kept).joined(separator: "\n")
        return joined.hasSuffix("\n") ? joined : joined + "\n"
    }

    /// `[` minus `]` in one TOML line, outside strings and its comment.
    static func bracketDepth(_ line: String) -> Int {
        var depth = 0
        var quote: Character?
        var escaped = false
        for character in line {
            if let open = quote {
                if escaped {
                    escaped = false
                } else if character == "\\", open == "\"" {
                    escaped = true
                } else if character == open {
                    quote = nil
                }
                continue
            }
            switch character {
            case "\"", "'": quote = character
            case "#": return depth
            case "[": depth += 1
            case "]": depth -= 1
            default: break
            }
        }
        return depth
    }
}
