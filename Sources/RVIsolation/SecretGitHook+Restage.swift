#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVSecrets

/// What the commit check's "Keep it instead?" needs from git: the staged
/// copy of one file, whether the hook's index is the one the commit
/// leaves behind, and staging exact bytes at a path. All use the index the
/// commit uses (`GIT_INDEX_FILE` when git set it), and paths are always
/// literal, never pathspecs (`*.env` names that file only).
extension SecretGitHook {
    /// The staged bytes of `path`, or nil when it is not staged as a blob
    /// of at most `SecretLeakScanner.maximumFileBytes`.
    public static func stagedContents(
        workTree: URL, path: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [UInt8]? {
        let gitEnv = gitEnvironment(inheriting: environment)
        guard let git = SecretCommandProviders.executable("git", environment: ProcessInfo.processInfo.environment),
            case .success(let blobs) = staged(git: git, workTree: workTree, environment: gitEnv),
            let blob = blobs.first(where: { $0.path == path }), blob.size <= SecretLeakScanner.maximumFileBytes,
            case .success(let files) = read([blob], git: git, workTree: workTree, environment: gitEnv)
        else { return nil }
        return files.first?.bytes
    }

    /// True when what the hook stages is what stays staged after the
    /// commit: no `GIT_INDEX_FILE` (plain `git commit`), or the repository's
    /// own `index` / `index.lock` (`git commit -a`, `-i`). False for the
    /// temporary `next-index-*.lock` of `git commit -- <paths>` (and
    /// anything else), where `.git/index` would keep the key.
    public static func commitsTheRealIndex(
        workTree: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> Bool {
        guard let index = environment["GIT_INDEX_FILE"], index.isEmpty == false else { return true }
        let current = currentDirectory
        let path = index.hasPrefix("/") ? index : current + "/" + index
        guard let git = SecretCommandProviders.executable("git", environment: ProcessInfo.processInfo.environment),
            let run = BoundedProcess.run(
                git, ["-C", workTree.path, "rev-parse", "--absolute-git-dir"],
                environment: gitEnvironment(inheriting: environment), maximumOutputBytes: 8 * 1024),
            run.status == 0
        else { return false }
        let gitDirectory = String(decoding: run.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        func real(_ path: String) -> String? {
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let url = URL(fileURLWithPath: path)
        guard ["index", "index.lock"].contains(url.lastPathComponent),
            let directory = real(url.deletingLastPathComponent().path), let expected = real(gitDirectory)
        else { return false }
        return directory == expected
    }

    /// Stages exactly `contents` (path → bytes) into the commit's index:
    /// `git hash-object -w --no-filters --stdin`, then `git update-index
    /// --cacheinfo` with the entry's current mode. Never `git add`, so
    /// neither a pathspec nor the worktree can add anything else.
    public static func restage(
        workTree: URL, contents: [String: Data], environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard contents.isEmpty == false,
            let git = SecretCommandProviders.executable("git", environment: ProcessInfo.processInfo.environment)
        else { return false }
        var gitEnv = gitEnvironment(inheriting: environment)
        gitEnv["GIT_LITERAL_PATHSPECS"] = "1"
        for path in contents.keys.sorted() {
            guard let data = contents[path], let mode = stagedMode(git: git, workTree: workTree, path: path, environment: gitEnv),
                let hashed = BoundedProcess.run(
                    git, ["-C", workTree.path, "hash-object", "-w", "--no-filters", "--stdin"], environment: gitEnv,
                    maximumOutputBytes: 1024, input: Array(data)),
                hashed.status == 0
            else { return false }
            let object = String(decoding: hashed.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard object.isEmpty == false, object.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                let updated = BoundedProcess.run(
                    git, ["-C", workTree.path, "update-index", "--cacheinfo", "\(mode),\(object),\(path)"],
                    environment: gitEnv),
                updated.status == 0
            else { return false }
        }
        return true
    }

    /// The staged entry's mode (`100644`, `100755`), for a regular file only.
    static func stagedMode(git: String, workTree: URL, path: String, environment: [String: String]) -> String? {
        guard let listed = BoundedProcess.run(
            git, ["-C", workTree.path, "ls-files", "--stage", "-z", "--", path], environment: environment,
            maximumOutputBytes: 64 * 1024),
            listed.status == 0
        else { return nil }
        let entries = splitNull(listed.stdout)
        // "<mode> <object> <stage>\t<path>": exactly one, at stage 0.
        guard entries.count == 1, let tab = entries[0].firstIndex(of: "\t"),
            String(entries[0][entries[0].index(after: tab)...]) == path
        else { return nil }
        let meta = entries[0][..<tab].split(separator: " ")
        guard meta.count == 3, meta[2] == "0", meta[0] == "100644" || meta[0] == "100755" else { return nil }
        return String(meta[0])
    }
}
