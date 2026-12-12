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
        guard let source else { return nil }
        guard let git else { return .gitUnavailable }
        guard isPlainRevision(source) else { return .gitFailed("an unusual source") }
        let runner = UndoGit(executable: git, repository: root, deadline: deadline)
        if let problem = UndoRepository.problem(root: root, runner: runner) { return .unsafeRepository(problem) }
        do throws(UndoSkip) {
            let tree = try runner.text(["rev-parse", "--verify", "-q", source + "^{tree}"])
            guard UndoGit.isObjectID(tree) else { return .gitFailed("rev-parse") }
            let inSource = try names(runner, ["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", tree, "--"] + relative)
            let tracked = Set(try names(runner, ["--literal-pathspecs", "ls-files", "-z", "--"] + relative))
            for name in inSource where tracked.contains(name) == false {
                guard ContinuousClock.now < deadline else { return .outOfTime }
                var info = stat()
                if lstat(root + "/" + name, &info) == 0 { return .untrackedOverwrite(name) }
            }
        } catch {
            return error
        }
        return nil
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
