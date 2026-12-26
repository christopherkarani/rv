#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The checks before a copy of a checkout or restore of named paths
/// (`UndoTarget.gitPathspecs`). The copy itself is the working-tree copy
/// (`UndoGitCopy`), which keeps every tracked file's unsaved change and
/// the index; these checks make sure that copy covers everything the
/// command can overwrite:
/// - every pathspec is a plain path strictly inside the repository (not
///   the repository itself, not `.git`, no glob or `:` magic, which git
///   would read as a pattern);
/// - with a source tree (`git checkout origin/x -- Sources`), no file the
///   source holds under those paths is in the working tree untracked:
///   git would overwrite it, and the copy keeps tracked files only.
///
/// The source is read from objects only (`ls-tree`) and the index only
/// (`ls-files`); the working tree is looked at with `lstat`, never by
/// git, so no filter of the repository's runs.
enum UndoPathspecs {
    /// Why the copy cannot cover the command, or nil when it can.
    static func problem(
        _ pathspecs: [String], source: String?, cwd: String, root: String, git: URL?,
        deadline: ContinuousClock.Instant
    ) -> UndoSkip? {
        guard pathspecs.isEmpty == false else { return .wholeRepository }
        guard let base = UndoKeeper.realPath(cwd) else { return .notInRepository }
        var relative: [String] = []
        for pathspec in pathspecs {
            switch inside(pathspec, base: base, root: root) {
            case .success(let path): relative.append(path)
            case .failure(let skip): return skip
            }
        }
        guard let git else { return .gitUnavailable }
        if let source, isPlainRevision(source) == false { return .gitFailed("an unusual source") }
        let runner = UndoGit(executable: git, repository: root, deadline: deadline)
        var settings: [String] = []
        if let problem = UndoRepository.problem(root: root, runner: runner, configNames: &settings) {
            return .unsafeRepository(problem)
        }
        do throws(UndoSkip) {
            if settings.contains("submodule.recurse"), try recursesIntoSubmodules(runner) {
                return .notCovered("submodule.recurse is on")
            }
            // The index under the paths: a submodule (gitlink), a
            // skip-worktree or assume-unchanged entry, or an unmerged one
            // is a change the copy does not see.
            var tracked = Set<String>()
            for entry in try names(runner, ["--literal-pathspecs", "ls-files", "-v", "-s", "-z", "--"] + relative) {
                guard let tab = entry.firstIndex(of: "\t") else { return .gitFailed("ls-files") }
                let fields = entry[..<tab].split(separator: " ")
                let name = String(entry[entry.index(after: tab)...])
                guard fields.count == 4, fields[0] == "H", fields[3] == "0" else { return .notCovered(name) }
                if fields[1] == "160000" { return .notCovered(name) }
                tracked.insert(name)
            }
            var written = Array(tracked)
            if let source {
                let tree = try runner.text(["rev-parse", "--verify", "-q", source + "^{tree}"])
                guard UndoGit.isObjectID(tree) else { return .gitFailed("rev-parse") }
                written = []
                for entry in try names(runner, ["--literal-pathspecs", "ls-tree", "-r", "-z", tree, "--"] + relative) {
                    guard let tab = entry.firstIndex(of: "\t") else { return .gitFailed("ls-tree") }
                    let name = String(entry[entry.index(after: tab)...])
                    if entry.hasPrefix("160000 ") { return .notCovered(name) }
                    written.append(name)
                }
            }
            if let problem = untrackedInTheWay(written, tracked: tracked, root: root, deadline: deadline) {
                return problem
            }
        } catch {
            return error
        }
        return nil
    }

    /// An untracked file the command would overwrite: the path itself, or
    /// any folder on its way that is a file or a link in the working tree
    /// (an untracked file `d` where the source holds `d/f`: git replaces
    /// it), or a folder where a tracked file was. A tracked one is in the
    /// copy.
    private static func untrackedInTheWay(
        _ written: [String], tracked: Set<String>, root: String, deadline: ContinuousClock.Instant
    ) -> UndoSkip? {
        var checked = Set<String>()
        for name in written {
            let parts = name.split(separator: "/")
            for count in 1...max(1, parts.count) {
                let path = parts.prefix(count).joined(separator: "/")
                guard checked.insert(path).inserted else { continue }
                guard ContinuousClock.now < deadline else { return .outOfTime }
                var info = stat()
                guard lstat(root + "/" + path, &info) == 0 else {
                    if errno == ENOENT || errno == ENOTDIR { break }
                    return .io(path, errno: errno)
                }
                let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
                if count < parts.count, isFolder { continue }
                if isFolder || tracked.contains(path) == false { return .untrackedOverwrite(path) }
            }
        }
        return nil
    }

    /// `submodule.recurse` set true: a checkout also rewrites submodules.
    private static func recursesIntoSubmodules(_ runner: UndoGit) throws(UndoSkip) -> Bool {
        let output = try runner.run(["config", "--type=bool", "--get", "submodule.recurse"])
        if output.status == 1 { return false }
        guard output.status == 0 else { throw .gitFailed("config") }
        return String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) != "false"
    }

    /// The pathspec as a path relative to `root`, or why it is not one
    /// rv can vouch for.
    static func inside(_ pathspec: String, base: String, root: String) -> Result<String, UndoSkip> {
        guard pathspec.isEmpty == false, pathspec.hasPrefix(":") == false, pathspec.hasPrefix("-") == false,
              pathspec.contains(where: { "*?[\\".contains($0) }) == false
        else { return .failure(.wholeRepository) }
        let joined = pathspec.hasPrefix("/") ? pathspec : base + "/" + pathspec
        let path = UndoPlan.lexicallyNormalized(joined)
        guard path.hasPrefix(root + "/"), path.count > root.count + 1 else {
            return .failure(path == root ? .wholeRepository : .outsideRepository(pathspec))
        }
        let rest = String(path.dropFirst(root.count + 1))
        guard rest.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) == false else {
            return .failure(.outsideRepository(pathspec))
        }
        return .success(rest)
    }

    /// A revision git cannot read as an option or a pathspec, with no
    /// whitespace or control bytes.
    static func isPlainRevision(_ text: String) -> Bool {
        guard text.isEmpty == false, text.hasPrefix("-") == false, text.count <= 255 else { return false }
        return text.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F }
    }

    private static func names(_ runner: UndoGit, _ arguments: [String]) throws(UndoSkip) -> [String] {
        let output = try runner.run(arguments)
        guard output.status == 0 else { throw .gitFailed(arguments.dropFirst().first ?? "git") }
        return output.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }
}
