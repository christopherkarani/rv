import Foundation
import RVDomain

/// Why rv kept a copy: the command went through in watch mode (or was cut
/// from the lean stop list), after the person unlocked it, or as an ask on
/// an agent with no prompt (the copy is what let it run).
public enum UndoReason: String, Sendable, Equatable, Codable {
    case watched
    case unlocked
    case asked
}

/// What a destructive command would throw away, as far as a copy goes.
public enum UndoTarget: Sendable, Equatable {
    /// Unsaved changes to tracked files and where HEAD is (`reset --hard`,
    /// `checkout -- .`, `restore`, `switch -f`): kept as git commits in the store.
    case gitWorkingTree
    /// Untracked files (`git clean -f`): kept as file copies.
    case gitUntracked
    /// Paths a delete removes (`rm`, `find -delete`, `unlink`), absolute
    /// and not resolved past their last component (a symlink is the link).
    case paths([UndoPath])
    /// The commit a local branch points at (`git branch -D name`): kept
    /// as a git copy whose HEAD is that commit, so `rv undo` brings the
    /// work back on a new branch.
    case gitBranch(String)
    /// Files outside the repository a write replaces (`cp a ~/x`, `> ~/x`,
    /// `mv a ~/x`), absolute and not resolved past their last component.
    /// Only those that exist as plain files when the copy is made are kept;
    /// a new file loses nothing.
    case outsidePaths([UndoPath])
    /// The working-tree files a checkout or restore of named paths
    /// overwrites (`git checkout -- Package.resolved`, `git checkout
    /// origin/x -- Sources`, `git restore Package.resolved`), each
    /// pathspec as written, relative to the request's `cwd`. `source` is
    /// the tree the files come from (nil: the index). Kept as
    /// `gitWorkingTree` keeps them, and whole only when every path is a
    /// plain path strictly inside the repository and, with a source, no
    /// untracked file there would be overwritten (`UndoPathspecs`). The
    /// lean stop list runs such a command only once this copy is whole.
    case gitPathspecs([String], source: String?)
}

/// One path a delete names.
public struct UndoPath: Sendable, Equatable, Codable {
    public var path: String
    /// rv's secret-path matcher named it: never copied.
    public var isSecret: Bool

    public init(path: String, isSecret: Bool = false) {
        self.path = path
        self.isSecret = isSecret
    }
}

/// A request to keep a copy, before the command runs.
public struct UndoRequest: Sendable, Equatable {
    public var target: UndoTarget
    /// The command's working directory; its repository is the scope.
    public var cwd: String
    /// The command as rv's records show it (redacted).
    public var command: String
    /// The agent host that ran it (`claude`).
    public var host: String
    public var reason: UndoReason
    /// The longest the copy may take; past it, rv skips with a note.
    public var budget: Duration
    /// When the copy must be done, fixed when the request is made (so
    /// time spent before the keep starts counts). Nil: `budget` from when
    /// the keep starts.
    public var deadline: ContinuousClock.Instant?
    /// Set when rv could not read the command (`LeanStops.cantCheck`): what
    /// it may change. A `gitWorkingTree` or `gitUntracked` copy then also
    /// covers, or names in a note, what git leaves out (ignored files,
    /// submodules), and is counted apart in the store: such commands run
    /// all day and must not push out copies kept before a destructive one.
    public var unread: UnreadWrites?

    public init(
        target: UndoTarget, cwd: String, command: String, host: String, reason: UndoReason,
        budget: Duration = UndoLimits.defaultBudget, deadline: ContinuousClock.Instant? = nil,
        unread: UnreadWrites? = nil
    ) {
        self.target = target
        self.cwd = cwd
        self.command = command
        self.host = host
        self.reason = reason
        self.budget = budget
        self.deadline = deadline
        self.unread = unread
    }

    /// What is asked, not when: two requests for the same copy are equal
    /// whenever they were made.
    public static func == (lhs: UndoRequest, rhs: UndoRequest) -> Bool {
        lhs.target == rhs.target && lhs.cwd == rhs.cwd && lhs.command == rhs.command && lhs.host == rhs.host
            && lhs.reason == rhs.reason && lhs.budget == rhs.budget && lhs.unread == rhs.unread
    }
}

/// Bounds that keep a copy from slowing a hook or filling a disk.
public enum UndoLimits {
    /// Copies older than this are pruned.
    public static let retention: TimeInterval = 7 * 24 * 60 * 60
    /// Largest copy, in bytes, before rv skips it with a note.
    public static let maxBytes: UInt64 = 256 * 1024 * 1024
    /// Most files and directories one copy may hold.
    public static let maxEntries = 20_000
    /// Deepest a kept tree may nest.
    public static let maxDepth = 64
    /// The whole store: at most this many copies and bytes; the oldest
    /// go first.
    public static let storeMaxCopies = 50
    public static let storeMaxBytes: UInt64 = 2 * 1024 * 1024 * 1024
    /// The same, apart, for copies kept before commands rv cannot read:
    /// two a command.
    public static let unreadMaxCopies = 20
    public static let unreadMaxBytes: UInt64 = 512 * 1024 * 1024
    /// Free space a copy must leave on the disk.
    public static let freeSpaceFloor: UInt64 = 1024 * 1024 * 1024
    /// The longest a copy may take on the hook path.
    public static let defaultBudget: Duration = .milliseconds(1_500)
}

/// Which commands get a copy. Pure: the analysis rv already made decides,
/// so only the destructive classes ever pay for a copy.
public enum UndoPlan {
    /// The copy `analysis` calls for, or nil when it throws nothing away
    /// that a copy could bring back.
    public static func target(for analysis: SemanticAnalysis, cwd: String) -> UndoTarget? {
        if let git = analysis.gitAction { return target(for: git) }
        if case .delete(let targets, _, _)? = analysis.filesystemAction {
            let paths = targets.compactMap { path(for: $0, cwd: cwd) }
            return paths.isEmpty ? nil : .paths(paths)
        }
        return nil
    }

    /// The files outside the repository a write `analysis` names would
    /// replace: an overwrite's targets, or a move's destination (and, when
    /// that is a folder, the source's name in it). Only for a write rv lets
    /// run (watch mode, or cut from the lean stop list): it is never a way
    /// back that lets a stop run. Targets inside the repository, protected
    /// ones and ones rv could not place are left out. Pure.
    public static func outsideTarget(for analysis: SemanticAnalysis, cwd: String) -> UndoTarget? {
        guard analysis.gitAction == nil, let action = analysis.filesystemAction else { return nil }
        var paths: [UndoPath] = []
        switch action {
        case .overwrite(let targets):
            paths = targets.filter(isOutside).compactMap { path(for: $0, cwd: cwd) }
        case .move(let sources, let destination):
            guard isOutside(destination), let into = path(for: destination, cwd: cwd) else { return nil }
            paths = [into]
            for source in sources {
                let name = (UndoPlan.lexicallyNormalized(source.apparent) as NSString).lastPathComponent
                guard name.isEmpty == false, name != "/", name.contains("$") == false else { continue }
                paths.append(UndoPath(path: into.path == "/" ? "/" + name : into.path + "/" + name, isSecret: into.isSecret))
            }
        case .delete, .chmod, .create, .read:
            return nil
        }
        return paths.isEmpty ? nil : .outsidePaths(paths)
    }

    /// Outside the repository, or with no repository to measure against.
    /// A protected target stops on its own, so it is never planned.
    private static func isOutside(_ target: FilesystemTarget) -> Bool {
        switch target.scope {
        case .outsideRepository, .unknown: true
        case .insideRepository, .protectedPath: false
        }
    }

    static func target(for git: GitAction) -> UndoTarget? {
        switch git {
        case .reset(.hard, _), .reset(.merge, _), .discardWorktree, .switchBranch(_, true),
            .restore(_, .worktree, _), .restore(_, .worktreeAndIndex, _):
            return .gitWorkingTree
        case .clean(true, false, _):
            return .gitUntracked
        case .deleteBranch(let name, _) where isPlainBranchName(name):
            return .gitBranch(name)
        default:
            return nil
        }
    }

    /// A branch name rv can look up as `refs/heads/<name>` without git
    /// reading it as an option, a revision expression or another ref.
    static func isPlainBranchName(_ name: String) -> Bool {
        guard name.isEmpty == false, name.hasPrefix("-") == false, name.count <= 255 else { return false }
        let forbidden: Set<Character> = [" ", "~", "^", ":", "?", "*", "[", "\\", "@", "{", "}"]
        return name.contains(where: { forbidden.contains($0) || ($0.asciiValue.map { $0 < 0x20 || $0 == 0x7F } ?? true) }) == false
            && name.contains("..") == false
    }

    /// The path a delete removes. A target rv resolved through a symlink
    /// is kept as written, so the copy is of the link, never of what it
    /// points at. A path rv could not place (`~`, a variable) is left out.
    static func path(for target: FilesystemTarget, cwd: String) -> UndoPath? {
        let isSecret = target.protectedMatch != nil
        if target.followedSymlink == false, target.canonical.hasPrefix("/") {
            return UndoPath(path: target.canonical, isSecret: isSecret)
        }
        let apparent = target.apparent
        guard apparent.isEmpty == false, apparent.hasPrefix("~") == false, apparent.contains("$") == false
        else { return nil }
        let joined = apparent.hasPrefix("/") ? apparent : (cwd.hasSuffix("/") ? cwd : cwd + "/") + apparent
        return UndoPath(path: lexicallyNormalized(joined), isSecret: isSecret)
    }

    /// `/a/./b/../c/` → `/a/c`. No filesystem access.
    static func lexicallyNormalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if parts.isEmpty == false { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
