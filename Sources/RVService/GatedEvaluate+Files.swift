import RVDomain
import RVEngine
import RVPolicy

extension GatedEvaluate {
    /// What rv's rules say of one file an agent reads or writes, with its
    /// file tool or a patch it types in its shell. The posture comes after.
    static func fileRuling(
        _ action: FileToolAction, allowPaths: SecretAllowPathSet,
        hostConfig: @autoclosure () -> MCPHostConfigGuard?, home: HomeDirectory?, cwd: WorkingDirectory?
    ) -> EvaluationResult {
        let secretPaths = SecretPathDecider(
            allowPaths: allowPaths, home: home, resolution: SecretPathCandidateResolver.resolution(home: home, cwd: cwd))
        let result = evaluateFileTool(action, secretPaths: secretPaths)
        if let search = action.search {
            return SecretFolderStop.tighten(result, command: search, secretPaths: secretPaths, cwd: cwd)
        }
        guard case .allow = result.decision, action.kind != .read else { return result }
        let path = action.path.rawValue
        // rv's own hook, service or binary files: the agent must not unhook
        // the guard watching it. Reads stay allowed.
        if WiringPathGuard.protects(path, home: home, cwd: cwd) { return WiringPathGuard.deny(path: path) }
        // What switches off or silences the commit check: the ignore file, a
        // repository's git config or hooks, the global git config.
        if touchesScanControls(path, home: home, cwd: cwd) || writesRVHook(path, home: home, cwd: cwd) {
            return SecretsScanGuard.deny(searchText: path)
        }
        // A host MCP config while rv's MCP gateway is in use.
        if let guarded = hostConfig(), MCPHostConfigDoor.protects(path, guard: guarded, home: home, cwd: cwd) {
            return MCPHostConfigDoor.deny(path: path)
        }
        return result
    }

    /// `result`, or the stop the file tool gets for a file that a patch
    /// typed in the command changes (`cd x && apply_patch <<'X'`).
    static func tightenPatches(
        _ result: EvaluationResult, command: ShellCommand, store: PolicyStoreInputs, home: HomeDirectory?,
        cwd: WorkingDirectory?
    ) -> EvaluationResult {
        guard case .allow = result.decision else { return result }
        let context = FilesystemAnalysisContext(workingDirectory: cwd, homeDirectory: home)
        for patched in PatchedFile.named(by: command, in: context) {
            let ruling = fileRuling(
                patched.file, allowPaths: store.allowPaths.effective, hostConfig: store.mcpHostConfigGuard, home: home,
                cwd: patched.folder)
            guard case .allow = ruling.decision else {
                return VerdictFloor.hold(result, EvaluationResult(
                    outcome: ruling.outcome, matchingView: result.matchingView, analysis: result.analysis))
            }
        }
        return result
    }
}
