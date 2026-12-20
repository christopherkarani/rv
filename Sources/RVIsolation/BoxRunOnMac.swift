import Foundation

/// Files that would run code on the Mac later, so a box's version of one
/// never lands without a yes (decision D1, 8 Dec 2026; built 19 Dec): git
/// hooks and the git settings that run programs, husky, direnv, editor
/// tasks, and the files that give agents hooks or MCP servers.
///
/// Pure apart from reading a small `.git/config` from the box.
public enum BoxRunOnMac {
    /// One file held, and when it would run.
    public struct Hold: Equatable, Sendable {
        public var relative: String
        public var when: String
    }

    /// When `relative` would run on the Mac, or nil for an ordinary file.
    /// `content` reads the box's version (only asked for `.git/config`).
    public static func when(_ relative: String, content: () -> String?) -> String? {
        let name = BoxPath.name(relative)
        if relative.hasPrefix(".git/hooks/") {
            guard name.hasSuffix(".sample") == false else { return nil }
            return name == "pre-commit" || name == "commit-msg" || name == "pre-push"
                ? "at every \(name == "pre-push" ? "push" : "commit")" : "when git runs it"
        }
        if relative == ".git/config" {
            guard let text = content()?.lowercased() else { return "when git runs" }
            return riskyGitSettings.contains(where: text.contains) ? "when git runs" : nil
        }
        if relative.hasPrefix(".husky/") { return "at every commit" }
        // direnv loads one in any folder you cd into.
        if name == ".envrc" { return "when you cd into the folder" }
        switch relative {
        case ".vscode/tasks.json", ".vscode/launch.json": return "from your editor"
        case ".claude/settings.json", ".claude/settings.local.json": return "as Claude Code hooks"
        case ".mcp.json", ".cursor/mcp.json", ".codex/config.toml": return "when an agent starts"
        case ".pre-commit-config.yaml", "lefthook.yml", ".lefthook.yml": return "at every commit"
        // What rv's review is told to look for (`rv review`): the agent it
        // reviews must not rewrite it unseen.
        case BoxCodeReview.rulesFile: return "as rv's review rules"
        default: return nil
        }
    }

    /// Git settings that run a program.
    static let riskyGitSettings = [
        "hookspath", "fsmonitor", "sshcommand", "[filter", "pager", "editor", "askpass", "program", "= !",
        "=!", "textconv", "credential",
    ]

    /// `review` with every held change as an item of its own (a git hook
    /// out of the `.git/` item, so dropping it keeps your commits), and the
    /// holds. Only changes that land something are held: a removal is not.
    static func separate(_ review: BoxReview, boxRoot: String) -> (review: BoxReview, holds: [Hold]) {
        var items: [BoxReviewItem] = []
        var holds: [Hold] = []
        for item in review.items {
            var rest: [BoxPathChange] = []
            for change in item.changes {
                let lands = change.kind == .added || change.kind == .changed
                if lands, change.isFolder == false,
                    let when = when(change.relative, content: {
                        BoxFileRead.contents(boxRoot + "/" + change.relative, limit: 1 << 20)
                            .map { String(decoding: $0, as: UTF8.self) }
                    })
                {
                    holds.append(Hold(relative: change.relative, when: when))
                    items.append(BoxReviewItem(id: change.relative, shape: .file, changes: [change]))
                } else {
                    rest.append(change)
                }
            }
            if rest.isEmpty == false {
                var kept = item
                kept.changes = rest
                items.append(kept)
            }
        }
        var split = review
        split.items = items
        return (split, holds.sorted { $0.relative < $1.relative })
    }
}
