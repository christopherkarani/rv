import Foundation
import RVDomain

/// Files that would run code on the Mac later, so a box's version of one
/// never lands without a yes (decision D1, 8 Dec 2026; built 19 Dec): git
/// hooks and the git settings that run programs, husky, direnv, editor
/// tasks, and the files that give agents hooks or MCP servers.
///
/// Names are compared the way a Mac's disk does, without case, and a link
/// at or above one of these places is held like the file it stands for.
///
/// Pure apart from reading small git files from the two trees.
public enum BoxRunOnMac {
    /// One file held, and when it would run.
    public struct Hold: Equatable, Sendable {
        public var relative: String
        public var when: String
    }

    /// When `relative` would run on the Mac, or nil for an ordinary file.
    /// `content` reads the box's version (only asked for a git config and a
    /// `.git` file), `before` the Mac's. `runs` are paths the project's own
    /// git config runs (``runs(gitConfig:project:)``).
    public static func when(
        _ relative: String, isLink: Bool = false, before: @autoclosure () -> String? = nil, runs: [String] = [],
        content: () -> String?
    ) -> String? {
        let path = folded(relative)
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return nil }
        if let git = parts.firstIndex(of: ".git") {
            return whenInGit(
                Array(parts[(git + 1)...]), folder: Array(parts[..<git]), isLink: isLink, before: { before() },
                content: content)
        }
        if isLink, guardedFolders.contains(name) { return "from the folder it stands for" }
        if runs.contains(where: { path == $0 || path.hasPrefix($0 + "/") || (isLink && $0.hasPrefix(path + "/")) }) {
            return "when git runs it"
        }
        if path.hasPrefix(".husky/") || path.hasPrefix(".lefthook/") { return "at every commit" }
        // direnv loads one in any folder you cd into.
        if name == ".envrc" { return "when you cd into the folder" }
        // An agent reads its folder's settings wherever it starts.
        if parts.count > 1 {
            switch (parts[parts.count - 2], name) {
            case (".claude", "settings.json"), (".claude", "settings.local.json"): return "as Claude Code hooks"
            case (".cursor", "mcp.json"), (".cursor", "hooks.json"), (".codex", "config.toml"), (".codex", "hooks.json"):
                return "when an agent starts"
            default: break
            }
        }
        if path.contains("/.claude/hooks/") || path.hasPrefix(".claude/hooks/") { return "as Claude Code hooks" }
        if name == ".mcp.json" { return "when an agent starts" }
        if parts.count == 1, lefthookFiles.contains(name) { return "at every commit" }
        switch path {
        case ".vscode/tasks.json", ".vscode/launch.json": return "from your editor"
        case ".pre-commit-config.yaml": return "at every commit"
        // What rv's review is told to look for (`rv review`): the agent it
        // reviews must not rewrite it unseen.
        case BoxCodeReview.rulesFile: return "as rv's review rules"
        default: return nil
        }
    }

    /// A name in a `.git`: `inside` is the way to it from there (empty for
    /// `.git` itself), `folder` the way to its checkout. The project's, a
    /// nested clone's and a submodule's (`.git/modules/<name>`) count alike:
    /// git reads each one's config and hooks when it runs in its folder.
    private static func whenInGit(
        _ inside: [String], folder: [String], isLink: Bool, before: () -> String?, content: () -> String?
    ) -> String? {
        if isLink { return "when git runs" }
        guard let first = inside.first, let name = inside.last else {
            // A `.git` file names the git folder to use; a submodule's is in
            // the project's own `.git/modules`, where this looks too.
            guard let text = content(), text.hasPrefix("gitdir:") else { return "when git runs" }
            let target = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard target.hasPrefix("/") == false, let git = inProject(target, from: folder),
                git.starts(with: [".git", "modules"]), git.count > 2
            else { return "when git runs" }
            return nil
        }
        let inModule = first == "modules"
        if inside.count > 1, inModule ? inside.dropLast().contains("hooks") : first == "hooks" {
            guard name.hasSuffix(".sample") == false else { return nil }
            return name == "pre-commit" || name == "commit-msg" || name == "pre-push"
                ? "at every \(name == "pre-push" ? "push" : "commit")" : "when git runs it"
        }
        let inWorktree = first == "worktrees"
        if name == "commondir", inModule || inside.count == (inWorktree ? 3 : 1) {
            // Where git reads the config and the hooks from instead. A
            // worktree's own names the `.git` it is in, and nothing else.
            let own = inWorktree && content()?.trimmingCharacters(in: .whitespacesAndNewlines) == "../.."
            return own ? nil : "when git runs"
        }
        guard name == "config" || name == "config.worktree", inModule || inWorktree || inside.count == 1
        else { return nil }
        guard let text = content() else { return "when git runs" }
        return BoxGitConfig.addsRisk(text, before: before()) ? "when git runs" : nil
    }

    /// Folders whose files are held: a link in place of one brings them in
    /// from wherever it points.
    private static let guardedFolders: Set<String> = [
        ".husky", ".lefthook", ".claude", ".cursor", ".codex", ".vscode", ".rv",
    ]

    private static let lefthookFiles = Set(["lefthook", "lefthook-local"].flatMap { name in
        ["yml", "yaml", "toml", "json"].flatMap { ["\(name).\($0)", ".\(name).\($0)"] }
    })

    /// `path` as a Mac's disk compares names: without case, and without the
    /// scalars HFS+ skips.
    static func folded(_ path: String) -> String {
        if path.utf8.allSatisfy({ $0 < 0x80 }) { return path.lowercased() }
        var kept = String.UnicodeScalarView()
        for scalar in path.unicodeScalars {
            switch scalar.value {
            case 0x200C...0x200F, 0x202A...0x202E, 0x206A...0x206F, 0xFEFF: continue
            default: kept.append(scalar)
            }
        }
        // Up, then down: a long s and a Kelvin sign become s and k.
        return String(kept).uppercased().lowercased()
    }

    /// `path` from `folder`, as names from the project's root; nil when it
    /// leaves the project.
    private static func inProject(_ path: String, from folder: [String]) -> [String]? {
        var names = folder
        for part in folded(path).split(separator: "/") where part != "." {
            if part == ".." {
                guard names.popLast() != nil else { return nil }
            } else {
                names.append(String(part))
            }
        }
        return names
    }

    /// The files and folders in `project` that the Mac's own `.git/config`
    /// has git run or read (`core.hooksPath = .githooks`, a filter's
    /// script): the box's version of one runs with no change to the config.
    /// `read` gives the text of a file in the project, so that what an
    /// included config file sets counts too.
    static func runs(
        gitConfig: String, project: String, home: String?, read: (String) -> String? = { _ in nil }
    ) -> [String] {
        runs(gitConfig: gitConfig, in: [".git"], project: project, home: home, depth: 0, read: read)
    }

    /// The same for a config file in `folder`, which its own includes start from.
    private static func runs(
        gitConfig: String, in folder: [String], project: String, home: String?, depth: Int, read: (String) -> String?
    ) -> [String] {
        BoxGitConfig.runs(gitConfig).flatMap { path, isInclude -> [String] in
            var path = path
            if path.hasPrefix("~/"), let home { path = home + path.dropFirst() }
            if path.hasPrefix(project + "/") {
                path.removeFirst(project.count + 1)
            } else if path.hasPrefix("/") || path.hasPrefix("~") {
                return []
            }
            guard let names = inProject(path, from: isInclude ? folder : []), names.isEmpty == false else { return [] }
            let relative = names.joined(separator: "/")
            // Git follows ten includes deep.
            guard isInclude, depth < 10, let text = read(relative) else { return [relative] }
            return [relative] + runs(
                gitConfig: text, in: names.dropLast(), project: project, home: home, depth: depth + 1, read: read)
        }
    }

    /// `review` with every held change as an item of its own (a git hook
    /// out of the `.git/` item, so dropping it keeps your commits), and the
    /// holds. Only changes that land something are held: a removal is not.
    static func separate(
        _ review: BoxReview, source: BoxHomecomingSource, boxRoot: String
    ) -> (review: BoxReview, holds: [Hold]) {
        let savedRoot = source.savedRoot
        func text(_ root: String, _ relative: String) -> String? {
            BoxFileRead.contents(root + "/" + relative, limit: 1 << 20).map { String(decoding: $0, as: UTF8.self) }
        }
        let runs = text(savedRoot, ".git/config").map {
            Self.runs(gitConfig: $0, project: source.project, home: UserRecord(uid: getuid())?.home, read: { text(savedRoot, $0) })
        } ?? []
        var items: [BoxReviewItem] = []
        var holds: [Hold] = []
        for item in review.items {
            var rest: [BoxPathChange] = []
            for change in item.changes {
                let lands = change.kind == .added || change.kind == .changed
                if lands, change.isFolder == false,
                    let when = when(
                        change.relative, isLink: change.isLink, before: text(savedRoot, change.relative), runs: runs,
                        content: { text(boxRoot, change.relative) })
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
