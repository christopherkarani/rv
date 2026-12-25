import RVDomain

func classifyFilesystemTarget(
    _ apparent: String,
    context: FilesystemAnalysisContext
) -> FilesystemTarget {
    if apparent == unboundedWriteSentinel {
        // M-02: the sentinel stands for a write no static bound covers, not
        // for the filesystem root. It must deny in every world: without this
        // it fell through to `.unknown` when the root was nil, and unprobed
        // worlds skip the unresolved tighten — silent allow.
        return FilesystemTarget(
            apparent: apparent,
            canonical: apparent,
            scope: .outsideRepository,
            kind: .unknown,
            resolution: .lexical
        )
    }
    if expandTildeUser(apparent) == .unknownUser {
        // `~nosuchuser/x`: the shell leaves it literal, but the guard
        // cannot place it, so it never classifies inside the repository
        // (matches `cd ~x` being untracked).
        return FilesystemTarget(
            apparent: apparent,
            canonical: apparent,
            scope: .outsideRepository,
            kind: .unknown,
            resolution: .lexical
        )
    }
    if let fact = context.fact(for: apparent) {
        return classifiedTarget(
            apparent: apparent,
            canonical: fact.canonical,
            followedSymlink: fact.followedSymlink,
            resolution: fact.resolution,
            context: context
        )
    }
    let canonical = lexicalFilesystemPath(
        apparent,
        workingDirectory: context.workingDirectory,
        homeDirectory: context.homeDirectory
    )
    return classifiedTarget(
        apparent: apparent,
        canonical: canonical,
        followedSymlink: false,
        resolution: .lexical,
        context: context
    )
}

/// Uncertain resolution never claims inside/outside. Fail-closed as unknown.
func filesystemScopeForResolution(
    _ resolution: FilesystemResolution,
    canonical: String,
    repositoryRoot: RepositoryRoot?,
    catalog: SecretPathCatalog,
    homeDirectory: HomePath? = nil
) -> FilesystemScope {
    if resolution == .uncertain {
        return .unknown
    }
    return classifyFilesystemScope(
        canonical: canonical,
        repositoryRoot: repositoryRoot,
        catalog: catalog,
        homeDirectory: homeDirectory
    )
}

/// A folder a wrapper named from home (`env -C ~/api`), which the unwrap
/// keeps as written, on `home`.
package func placingHome(_ folder: WorkingDirectory, home: HomePath?) -> WorkingDirectory {
    guard folder.rawValue.hasPrefix("~") else { return folder }
    return WorkingDirectory(
        validating: lexicalFilesystemPath(folder.rawValue, workingDirectory: nil, homeDirectory: home)) ?? folder
}

public func lexicalFilesystemPath(
    _ apparent: String,
    workingDirectory: WorkingDirectory?,
    homeDirectory: HomePath?
) -> String {
    let expanded = expandHomeAlias(apparent, homeDirectory: homeDirectory)
    let absolute: String
    if expanded.hasPrefix("/") {
        absolute = expanded
    } else if let workingDirectory {
        absolute = joinFilesystemPath(workingDirectory.rawValue, expanded)
    } else {
        absolute = expanded
    }
    return collapseFilesystemPath(absolute)
}

func classifyFilesystemScope(
    canonical: String,
    repositoryRoot: RepositoryRoot?,
    catalog: SecretPathCatalog,
    homeDirectory: HomePath? = nil
) -> FilesystemScope {
    if let rule = catalog.firstMatch(of: canonical) {
        return .protectedPath(SecretPathMatch(rule))
    }
    // rv's own wiring (hook configs, binaries, service units) is protected
    // even inside a repository rooted at `$HOME`: same table as the
    // file-tool door, so the two doors cannot drift. Only writes act on it.
    // Host settings files that can disable hooks are protected at every
    // scope, project and local included.
    if let homeDirectory, RVWiringPaths.matches(canonical, home: homeDirectory.rawValue) {
        return .protectedPath(rvWiringMatch)
    }
    if RVWiringPaths.isHostSettingsFile(canonical) {
        return .protectedPath(rvWiringMatch)
    }
    if isGitInternalPath(canonical) {
        return .protectedPath(gitInternalsMatch)
    }
    guard let repositoryRoot else { return .unknown }
    if isInsideRepository(canonical, root: repositoryRoot.rawValue) {
        return .insideRepository
    }
    return .outsideRepository
}

/// Git's own state: hooks and config run code, the files of a rebase are
/// the proof the rebase-recovery override trusts, and deleting `.git`
/// destroys history. Git commands maintain it; an agent's direct writes, creates,
/// moves, and deletes there are a protected-path mutation. Reads stay
/// allowed (a protected scope only denies write-like effects).
let gitInternalsMatch = SecretPathMatch(pattern: "git-internals", category: .host)

/// The repository root as a delete target (`protectingRepositoryRoot`):
/// removing it removes the project and its history.
let repositoryRootMatch = SecretPathMatch(
    pattern: ActionPolicyEngine.Builtin.repositoryRootPattern, category: .host)

/// rv's wiring (`RVWiringPaths`): its rule id is the file door's, so the
/// observe floor recognises a shell-door hit.
let rvWiringMatch = SecretPathMatch(pattern: RVWiringPaths.pattern, category: .host)

/// True when `canonical` is a `.git` directory (or gitdir file) or lies
/// inside one, in any repository or nested checkout. Case-folded: on a
/// case-insensitive volume `.GIT/hooks` is the same directory.
func isGitInternalPath(_ canonical: String) -> Bool {
    canonical.split(separator: "/", omittingEmptySubsequences: true).contains { $0.lowercased() == ".git" }
}

func classifyFilesystemKind(_ canonical: String) -> FilesystemResourceKind {
    let parts = canonical.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    if parts.contains(where: { generatedPathNames.contains($0) }) {
        return .generatedOutput
    }
    if let last = parts.last {
        if let dot = last.lastIndex(of: "."), dot != last.startIndex {
            let ext = String(last[dot...]).lowercased()
            if sourceExtensions.contains(ext) {
                return .sourceCode
            }
        }
    }
    if parts.contains(where: { sourceDirectoryNames.contains($0) }) {
        return .sourceCode
    }
    return .unknown
}

private func classifiedTarget(
    apparent: String,
    canonical: String,
    followedSymlink: Bool,
    resolution: FilesystemResolution,
    context: FilesystemAnalysisContext
) -> FilesystemTarget {
    FilesystemTarget(
        apparent: apparent,
        canonical: canonical,
        scope: filesystemScopeForResolution(
            resolution,
            canonical: canonical,
            repositoryRoot: context.repositoryRoot,
            catalog: context.catalog,
            homeDirectory: context.homeDirectory
        ),
        kind: classifyFilesystemKind(canonical),
        followedSymlink: followedSymlink,
        resolution: resolution
    )
}

private func expandHomeAlias(_ path: String, homeDirectory: HomePath?) -> String {
    if case .expanded(let expanded) = expandTildeUser(path) {
        return expanded
    }
    guard let homeDirectory, isHomeAliasPath(path) else {
        return path
    }
    let home = homeDirectory.rawValue
    if path == "~" || path == "$HOME" || path == "${HOME}" {
        return home
    }
    if path.hasPrefix("~/") {
        return joinFilesystemPath(home, String(path.dropFirst(2)))
    }
    if path.hasPrefix("$HOME/") {
        return joinFilesystemPath(home, String(path.dropFirst(6)))
    }
    return joinFilesystemPath(home, String(path.dropFirst(8)))
}

private func joinFilesystemPath(_ left: String, _ right: String) -> String {
    if right.hasPrefix("/") { return right }
    if left == "/" { return "/" + right }
    if left.hasSuffix("/") { return left + right }
    return left + "/" + right
}

func collapseFilesystemPath(_ path: String) -> String {
    let absolute = path.hasPrefix("/")
    var parts: [String] = []
    for component in path.split(separator: "/", omittingEmptySubsequences: true) {
        if component == "." { continue }
        if component == ".." {
            if parts.isEmpty == false {
                parts.removeLast()
            }
            continue
        }
        parts.append(String(component))
    }
    if absolute {
        return "/" + parts.joined(separator: "/")
    }
    return parts.joined(separator: "/")
}

private func isInsideRepository(_ canonical: String, root: String) -> Bool {
    let normalizedRoot = collapseFilesystemPath(root)
    if canonical == normalizedRoot { return true }
    let prefix = normalizedRoot == "/" ? "/" : normalizedRoot + "/"
    return canonical.hasPrefix(prefix)
}

private let generatedPathNames: Set<String> = [
    ".build", "build", "dist", "DerivedData", "node_modules", "target",
    ".swiftpm", "Pods", "__pycache__", ".gradle", "out", ".next", "coverage",
]

private let sourceDirectoryNames: Set<String> = [
    "Sources", "src", "lib", "app",
]

private let sourceExtensions: Set<String> = [
    ".swift", ".c", ".h", ".hh", ".hpp", ".m", ".mm", ".cc", ".cpp", ".cxx",
    ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py", ".go", ".rs",
    ".java", ".kt", ".kts", ".rb", ".sh", ".zsh", ".bash",
]
