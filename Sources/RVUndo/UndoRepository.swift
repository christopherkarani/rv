#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Which repositories rvd may run git in. A repository is the agent's to
/// shape, so its `.git` can be set up to send git elsewhere: a `gitdir:`
/// file or a link (git would follow it, or walk up to a parent repo), an
/// object folder or a file git reads (`HEAD`, `config`, `index`,
/// `packed-refs`) that is a link out of the repository, alternates (git
/// would read objects from anywhere), or a partial clone (git would
/// fetch, running the remote's transport). rvd refuses all of them
/// before git runs.
///
/// These are point-in-time checks, defence in depth; the guards that hold
/// even if the repository changes right after them are in `UndoGit` (no
/// transport, no lazy fetch, no hooks, git pinned to `<root>/.git`, and
/// nothing written in the repository: objects go to rv's store, no refs).
public enum UndoRepository {
    /// Extensions a repository may have and still be kept: the object
    /// format (SHA-256 repositories).
    static let allowedExtensions: Set<String> = ["extensions.objectformat"]

    /// The nearest directory at or above `cwd` holding `.git`, resolved,
    /// when that `.git` is a plain directory (not a link, a `gitdir:`
    /// file, or anything else). Nil otherwise: rv never walks past a
    /// `.git` it cannot use to a parent repository.
    public static func root(from cwd: String) -> String? {
        guard var path = UndoKeeper.realPath(cwd) else { return nil }
        while true {
            var info = stat()
            if lstat(path == "/" ? "/.git" : path + "/.git", &info) == 0 {
                return info.st_mode & S_IFMT == S_IFDIR ? path : nil
            }
            if path == "/" { return nil }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    /// The project `cwd` is in, resolved: the nearest folder at or above it
    /// holding a `.git` of any kind, a worktree's or a submodule's file
    /// too. File copies belong to it; rv runs git only in a `root`.
    public static func project(from cwd: String) -> String? {
        guard var path = UndoKeeper.realPath(cwd) else { return nil }
        while path != "/" {
            var info = stat()
            if lstat(path + "/.git", &info) == 0 { return path }
            path = (path as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// True when no `.git` of any kind (folder, `gitdir:` file, link) is at
    /// or above `cwd`: git finds no repository there, so a checkout run
    /// there overwrites nothing. A `.git` rv cannot use (a worktree's file)
    /// is a repository all the same: false.
    public static func isOutsideEveryRepository(_ cwd: String) -> Bool {
        guard var path = UndoKeeper.realPath(cwd) else { return false }
        while true {
            var info = stat()
            if lstat(path == "/" ? "/.git" : path + "/.git", &info) == 0 { return false }
            guard errno == ENOENT else { return false }
            if path == "/" { return true }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    /// Why `root` is not a repository rvd may run git in, or nil when it
    /// is. Runs `git config` and `rev-parse` (hardened) after the folder
    /// checks.
    static func problem(root: String, runner: UndoGit) -> String? {
        var names: [String] = []
        return problem(root: root, runner: runner, configNames: &names)
    }

    /// The same, with the names of every setting git reads there (lower
    /// case) for the caller's own checks.
    static func problem(root: String, runner: UndoGit, configNames names: inout [String]) -> String? {
        if let reason = foldersProblem(root: root, deadline: runner.deadline) { return reason }
        let gitDir = root + "/.git"
        let config: UndoGit.Output
        do {
            config = try runner.run(["config", "--list", "--name-only"])
        } catch {
            return "git could not read its config"
        }
        guard config.status == 0 else { return "git could not read its config" }
        names = String(decoding: config.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.lowercased() }
        if let reason = configProblem(names) { return reason }
        guard let absolute = try? runner.text(["rev-parse", "--absolute-git-dir"]),
            let real = UndoKeeper.realPath(gitDir), UndoKeeper.realPath(absolute) == real
        else { return "git does not use this folder's .git" }
        return nil
    }

    /// Files in `.git` that git reads: each, when there, a plain file.
    static let plainFiles = ["HEAD", "config", "index", "packed-refs"]

    /// The folder checks alone (no git run): `.git`, its object and ref
    /// folders are plain folders, the files git reads are plain files,
    /// and nothing borrows objects. Bounded by `deadline`.
    static func foldersProblem(root: String, deadline: ContinuousClock.Instant) -> String? {
        guard ContinuousClock.now < deadline else { return "there was no time left to check it" }
        let gitDir = root + "/.git"
        guard kind(gitDir) == .directory else { return ".git is not a plain folder" }
        for folder in ["objects", "refs"] where kind(gitDir + "/" + folder) != .directory {
            return ".git/\(folder) is not a plain folder"
        }
        switch kind(gitDir + "/objects/info") {
        case .missing, .directory: break
        default: return ".git/objects/info is not a plain folder"
        }
        for file in plainFiles {
            switch kind(gitDir + "/" + file) {
            case .missing, .file: continue
            default: return ".git/\(file) is not a plain file"
            }
        }
        if kind(gitDir + "/objects/info/alternates") != .missing { return "it borrows objects (alternates)" }
        if let linked = linkedObjectFolder(gitDir + "/objects", deadline: deadline) {
            return ".git/objects/\(linked) is a link"
        }
        return nil
    }

    /// A partial clone, a promisor remote, or an extension rv does not
    /// know. Pure.
    static func configProblem(_ names: [String]) -> String? {
        for name in names {
            if name == "extensions.partialclone" { return "it is a partial clone" }
            if name.hasPrefix("remote."), name.hasSuffix(".promisor") { return "it is a partial clone" }
            if name.hasPrefix("extensions."), allowedExtensions.contains(name) == false {
                return "it uses \(name)"
            }
        }
        return nil
    }

    enum Kind: Equatable {
        case missing
        case directory
        case file
        case other
    }

    static func kind(_ path: String) -> Kind {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? .missing : .other }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        default: return .other
        }
    }

    /// The first `objects/xx` fan-out entry that is not a plain folder.
    private static func linkedObjectFolder(_ objects: String, deadline: ContinuousClock.Instant) -> String? {
        guard let fd = try? UndoTree.openDirectory(objects) else { return "." }
        let budget = UndoBudget(maxEntries: 100_000, deadline: deadline)
        guard let names = try? UndoTree.names(in: fd, shown: objects, budget: budget) else { return "." }
        for name in names where name.utf8.count == 2 || name == "pack" || name == "info" {
            var info = stat()
            guard fstatat(fd.raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                return name
            }
        }
        return nil
    }
}
