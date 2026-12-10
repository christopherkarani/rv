import Foundation

/// The end-of-turn hooks that record a box turn for `rv undo`
/// (``BoxTurnVerb``), laid over the box home every launch like the other
/// rv-owned settings:
///
/// - Claude Code: a `Stop` hook (after every turn) and a `SessionStart`
///   hook in `~/.claude/settings.json`, beside the user's own hooks.
/// - Codex: `notify`, which Codex runs after every turn
///   (`agent-turn-complete`, a JSON argument rv ignores). It replaces a
///   copied `notify`: that one names a Mac program, which can't run in
///   the box.
/// - Antigravity: no end-of-turn hook rv can rely on. The holder records
///   a checkpoint when every session starts, so `rv undo` takes agy back
///   to where the session began, in one step.
enum BoxTurnHooks {
    static func files(_ agent: BoxAgentLogin, over home: BoxHomeStagingPlan) -> [BoxHomeFile] {
        switch agent {
        case .claude:
            let path = ".claude/settings.json"
            let settings = home.file(path).flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] } ?? [:]
            return BoxHomeStaging.json(claude(settings)).map { [BoxHomeFile(path: path, contents: $0)] } ?? []
        case .codex:
            let text = home.file(CodexConfigFile.path).map { String(decoding: $0.contents, as: UTF8.self) } ?? ""
            return [BoxHomeFile(path: CodexConfigFile.path, contents: Data(codex(text).utf8))]
        case .agy:
            return []
        }
    }

    /// `settings` with rv's Stop and SessionStart hooks, each once.
    static func claude(_ settings: [String: Any]) -> [String: Any] {
        var settings = settings
        var events = settings["hooks"] as? [String: Any] ?? [:]
        for (event, command) in [("Stop", BoxTurnVerb.hookCommand), ("SessionStart", BoxTurnVerb.startHookCommand)] {
            var groups = events[event] as? [[String: Any]] ?? []
            let present = groups.contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { $0["command"] as? String == command }
            }
            if present == false {
                groups.append(["hooks": [["type": "command", "command": command, "timeout": 120] as [String: Any]]])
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
    static func codex(_ text: String) -> String {
        var kept: [String] = []
        var inTable = false
        var skippingArray = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if skippingArray {
                if trimmed.contains("]") { skippingArray = false }
                continue
            }
            if trimmed.hasPrefix("[") { inTable = true }
            if inTable == false, CodexConfigFile.tomlKey(trimmed) == "notify" {
                let value = trimmed.drop { $0 != "=" }.dropFirst().trimmingCharacters(in: .whitespaces)
                skippingArray = value.hasPrefix("[") && value.contains("]") == false
                continue
            }
            kept.append(line)
        }
        while kept.first?.isEmpty == true { kept.removeFirst() }
        let joined = ([codexNotifyLine] + kept).joined(separator: "\n")
        return joined.hasSuffix("\n") ? joined : joined + "\n"
    }
}
