import Foundation
import RVDomain
import RVEngine

extension PackageScriptGate {
    // MARK: - Script graph

    /// Memoised walk over one package's scripts: each name is evaluated at
    /// most once, a cycle is unresolved, and the total number of bodies
    /// evaluated is bounded. A body the packs allowed but that carries an
    /// inline program only the judge could read is unresolved (the judge
    /// never sees bodies); `allBodiesSafe` records whether every body read
    /// is itself a safe-lane command.
    struct ScriptGraph {
        let scripts: [String: String]
        let packageCwd: WorkingDirectory
        let evalBody: (ShellCommand, WorkingDirectory?) -> EvaluationResult
        var memo: [String: Verdict] = [:]
        var onStack: Set<String> = []
        var evaluations = 0
        var allBodiesSafe = true

        mutating func check(_ name: String, depth: Int) -> Verdict {
            if let known = memo[name] { return known }
            if onStack.contains(name) { return .unresolved }
            onStack.insert(name)
            defer { onStack.remove(name) }
            var unresolved = false
            for key in ["pre\(name)", name, "post\(name)"] {
                guard let body = scripts[key] else { continue }
                evaluations += 1
                guard evaluations <= PackageScriptGate.maxBodyEvaluations else { return .unresolved }
                let result = evalBody(ShellCommand(rawValue: body), packageCwd)
                switch result.decision {
                case .allow: break
                // Says nothing about the scripts after it: read those too.
                case .indeterminate(.secretSearchUnfinished): unresolved = true
                case .deny, .indeterminate: return .deny(result)
                }
                if result.readings(of: ShellCommand(rawValue: body)).contains(where: { InlineProgramGuard.requiresJudge($0) }) {
                    unresolved = true
                }
                allBodiesSafe = allBodiesSafe && SafeCommandLane.isSafe(body)
                switch nested(body, depth: depth) {
                case .clear: break
                case .deny(let hit): return .deny(hit)
                case .unresolved, .needsJudge: unresolved = true
                }
            }
            let verdict: Verdict = unresolved ? .unresolved : .clear(allBodiesSafe: true)
            memo[name] = verdict
            return verdict
        }

        /// Runner invocations inside one body, followed in this package.
        /// A cd, prefix, workspace or override inside the body means the
        /// nested runner may read another package: unresolved.
        private mutating func nested(_ body: String, depth: Int) -> Verdict {
            let body = ShellPipeline.droppingRVRun(body) ?? body
            let launched = launchedCommands(body)
            let bodyTokens = PackageScriptGate.tokens(in: body)
            let movesCwd = PackageScriptGate.changesDirectory(launched, bodyTokens)
            let overrides = PackageScriptGate.setsOverride(bodyTokens, launched)
                || PackageScriptGate.wrapperChangesDirectory(bodyTokens)
            var unresolved = launchIsTruncated(body)
            if PackageScriptGate.hidesRunner(body, launched) { unresolved = true }
            // As at the top level: a unit outside the read-only allowlist
            // may rewrite the manifest before a nested runner in it or
            // after it reads one.
            var treeMutated = false
            for unit in PackageScriptGate.chainUnits(body) {
                let unitLaunched = launchedCommands(unit.text)
                let unitMutates = !launchedCommandsAsWritten(unit.text).allSatisfy(PackageScriptGate.isReadOnly)
                for argv in unitLaunched {
                    guard let invocation = PackageScriptGate.scriptInvocation(in: argv) else { continue }
                    if invocation.runsNothing { continue }
                    // Nested runs stay strict: a bin run inside a body is
                    // hidden from the judge, which never sees bodies.
                    guard !invocation.unresolvable, !invocation.runsBin(in: scripts), invocation.prefixDir == nil,
                          !movesCwd, !overrides, !treeMutated, !unitMutates, depth < PackageScriptGate.maxDepth
                    else {
                        unresolved = true
                        continue
                    }
                    for name in invocation.scriptNames(in: scripts) {
                        switch check(name, depth: depth + 1) {
                        case .clear: continue
                        case .deny(let hit): return .deny(hit)
                        case .unresolved, .needsJudge: unresolved = true
                        }
                    }
                }
                if unitMutates || !PackageScriptGate.unitIsReadOnly(unit.text) { treeMutated = true }
            }
            return unresolved ? .unresolved : .clear(allBodiesSafe: true)
        }
    }

    // MARK: - Paths

    /// Resolve a `cd` target. Bare `cd` (nil) goes home; `~` and `$HOME`
    /// expand; any other `$` expansion is untracked (nil).
    static func resolveCD(_ target: String?, from cwd: String?, home: HomePath?) -> String? {
        guard let target else {
            return home?.rawValue ?? FileManager.default.homeDirectoryForCurrentUser.path
        }
        return resolvePath(target, from: cwd, home: home)
    }

    static func resolvePath(_ target: String, from cwd: String?, home: HomePath?) -> String? {
        let homePath = home?.rawValue ?? FileManager.default.homeDirectoryForCurrentUser.path
        var value = target
        if value == "~" { return homePath }
        if value.hasPrefix("~/") { value = homePath + String(value.dropFirst()) }
        if value == "$HOME" { return homePath }
        if value.hasPrefix("$HOME/") { value = homePath + String(value.dropFirst(5)) }
        if value == "-" || value.contains("$") || value.contains("`") || value.contains("~") { return nil }
        if value.hasPrefix("/") { return value }
        guard let cwd else { return nil }
        return (cwd as NSString).appendingPathComponent(value)
    }

    enum ManifestLookup: Equatable {
        case found(URL)
        /// Absolute cwd, every directory up to `/` read, no manifest.
        case none
        /// A relative cwd (rvd's own cwd is not the agent's), a directory
        /// that could not be read, or another manifest format (pnpm's
        /// `package.yaml`/`package.json5`) the gate does not parse.
        case unknown
    }

    static let alternateManifests = ["package.yaml", "package.json5"]

    /// Walks up to the filesystem root from the physical cwd, as the
    /// runners do (`process.cwd()` is getcwd: symlinks resolved).
    static func locateManifest(from cwd: String) -> ManifestLookup {
        guard cwd.hasPrefix("/"), let physical = physicalDirectory(cwd) else { return .unknown }
        var dir = URL(fileURLWithPath: physical, isDirectory: true)
        while true {
            let manifest = entry(dir.appendingPathComponent("package.json").path)
            if manifest == .unknown { return .unknown }
            for alternate in alternateManifests where entry(dir.appendingPathComponent(alternate).path) != .absent {
                return .unknown
            }
            if manifest == .present { return .found(dir) }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return .none }
            dir = parent
        }
    }

    /// The directory a runner started in `cwd` reports as its cwd, with
    /// every symlink resolved. nil when it does not exist (yet), is not a
    /// directory, cannot be resolved, or when a `..` reads differently to
    /// the shell (lexical, `cd link/..`) and the kernel (physical).
    static func physicalDirectory(_ cwd: String) -> String? {
        // `standardized` is lexical; `standardizedFileURL` resolves a `..`
        // through a symlink physically.
        let lexical = URL(fileURLWithPath: cwd, isDirectory: true).standardized.path
        guard let physical = realPath(cwd), realPath(lexical) == physical else { return nil }
        var info = stat()
        // unsafe: stat gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call.
        guard unsafe stat(physical, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return physical
    }

    private static func realPath(_ path: String) -> String? {
        // unsafe: realpath gets String arguments as C strings that live for the call; C strings are copied
        // into a String at once; memory the C call malloc'd is freed once, after the copy.
        guard let resolved = unsafe realpath(path, nil) else { return nil }
        defer { unsafe free(resolved) }
        return unsafe String(cString: resolved)
    }

    private enum Entry { case present, absent, unknown }

    /// Present, positively absent (ENOENT), or unknown (no permission, a
    /// path component that is not a directory, any other error).
    private static func entry(_ path: String) -> Entry {
        var info = stat()
        // unsafe: stat gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call.
        if unsafe stat(path, &info) == 0 { return .present }
        return errno == ENOENT ? .absent : .unknown
    }

    /// nil only when package.json exists but cannot be parsed (or its
    /// `scripts` is malformed). A missing `scripts` key is an empty
    /// graph: the runner errors and executes nothing.
    static func loadScripts(_ packageDir: URL) -> [String: String]? {
        let file = packageDir.appendingPathComponent("package.json")
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        guard let raw = root["scripts"] else { return [:] }
        guard let scripts = raw as? [String: String] else { return nil }
        return scripts
    }
}
