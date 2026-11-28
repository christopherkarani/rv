import Foundation

/// What the commit check's "Keep it instead?" needs from git: the staged
/// copy of one file, and staging that file again after rv rewrote it.
/// Both use the index the commit uses (`GIT_INDEX_FILE` when git set it).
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

    /// `git add -- <paths>` into the commit's index. True when git said yes.
    public static func restage(
        workTree: URL, paths: [String], environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard paths.isEmpty == false,
            let git = SecretCommandProviders.executable("git", environment: ProcessInfo.processInfo.environment),
            let run = BoundedProcess.run(
                git, ["-C", workTree.path, "add", "--"] + paths, environment: gitEnvironment(inheriting: environment))
        else { return false }
        return run.status == 0
    }
}
