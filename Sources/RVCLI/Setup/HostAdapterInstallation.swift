import Foundation
import RVDomain
import RVHooks
import RVPresentation

/// Inspected Host adapter path, including bytes needed to rewrite owned files.
enum HostAdapterInstallation: Equatable, Sendable {
    case missing(OwnedHostAdapterPath)
    case absentFile(OwnedHostAdapterPath)
    case occupied(OwnedHostAdapterPath)
    case broken(path: OwnedHostAdapterPath, existingData: Data)
    case wired(path: OwnedHostAdapterPath, existingData: Data)

    /// File-tool door on this Host adapter. `companionJSON` is the
    /// `hooks.json` of Codex or Cursor.
    func fileTools(companionJSON: Data? = nil) -> DoctorFileToolsState {
        HostWiring.fileTools(
            host: ownedPath.host,
            adapterBytes: adapterBytesIfWired,
            companionJSON: companionJSON
        )
    }

    /// Bytes only when the setup slot is `.wired`. Other states pass `nil` so
    /// Claude / Grok / Cursor / Antigravity file-tool is `.notApplicable`.
    fileprivate var adapterBytesIfWired: Data? {
        guard case .wired(_, let data) = self else {
            return nil
        }
        return data
    }

    private var ownedPath: OwnedHostAdapterPath {
        switch self {
        case .missing(let path), .absentFile(let path), .occupied(let path):
            path
        case .broken(path: let path, _), .wired(path: let path, _):
            path
        }
    }

    /// What setup should do for this installation, given `--force`.
    func setupPlan(force: Bool) -> HostAdapterSetupPlan {
        switch self {
        case .missing:
            .skipUndetected
        case .occupied:
            force ? .forceClearThenWrite : .skipOccupied
        case .absentFile:
            .write(existingData: nil)
        case .broken(_, let data), .wired(_, let data):
            .write(existingData: data)
        }
    }

    /// What uninstall should do for this installation.
    var uninstallPlan: HostAdapterUninstallPlan {
        switch self {
        case .broken, .wired:
            .remove
        case .occupied:
            .leaveOccupied
        case .missing, .absentFile:
            .skip
        }
    }

    /// Doctor / setup-facing installation state for this path.
    var state: DoctorHostState {
        switch self {
        case .missing:
            .missing
        case .absentFile:
            .absentFile
        case .occupied:
            .occupied
        case .broken:
            .broken
        case .wired:
            .wired
        }
    }
}

enum HostAdapterSetupPlan: Equatable, Sendable {
    case skipUndetected
    case skipOccupied
    case forceClearThenWrite
    case write(existingData: Data?)
}

enum HostAdapterUninstallPlan: Equatable, Sendable {
    case remove
    case leaveOccupied
    case skip
}

/// Closed snapshot of installation state for every v1 Host.
struct HostAdapterInstallationSnapshot: Equatable, Sendable {
    private var grok: HostAdapterInstallation
    private var pi: HostAdapterInstallation
    private var openCode: HostAdapterInstallation
    private var claude: HostAdapterInstallation
    private var openClaw: HostAdapterInstallation
    private var hermes: HostAdapterInstallation
    private var codex: HostAdapterInstallation
    private var cursor: HostAdapterInstallation
    private var antigravity: HostAdapterInstallation
    private var muse: HostAdapterInstallation
    /// File-tool matchers of Codex and Cursor live in `hooks.json`, not in
    /// the adapter script.
    private var codexHooksJSON: Data?
    private var cursorHooksJSON: Data?

    init(
        grok: HostAdapterInstallation,
        pi: HostAdapterInstallation,
        openCode: HostAdapterInstallation,
        claude: HostAdapterInstallation,
        openClaw: HostAdapterInstallation,
        hermes: HostAdapterInstallation,
        codex: HostAdapterInstallation,
        cursor: HostAdapterInstallation,
        antigravity: HostAdapterInstallation,
        muse: HostAdapterInstallation,
        codexHooksJSON: Data? = nil,
        cursorHooksJSON: Data? = nil
    ) {
        self.grok = grok
        self.pi = pi
        self.openCode = openCode
        self.claude = claude
        self.openClaw = openClaw
        self.hermes = hermes
        self.codex = codex
        self.cursor = cursor
        self.antigravity = antigravity
        self.muse = muse
        self.codexHooksJSON = codexHooksJSON
        self.cursorHooksJSON = cursorHooksJSON
    }

    /// Returns the doctor-facing state for `host`.
    func state(for host: HookHost) -> DoctorHostState {
        installation(for: host).state
    }

    /// File-tool door for `host`. Doctor consumes this; it does not re-parse adapter bytes.
    func fileTools(for host: HookHost) -> DoctorFileToolsState {
        let companions: [HookHost: Data?] = [.codex: codexHooksJSON, .cursor: cursorHooksJSON]
        return HostWiring.fileTools(
            host: host,
            adapterBytes: installation(for: host).adapterBytesIfWired,
            companionJSON: companions[host] ?? nil
        )
    }

    /// Lost-hook memory (`WiredAgentsRecord`): an agent rv wired before
    /// that is no longer detected reads as one whose hook file is absent,
    /// so `rv setup` puts the hook back. Only where nothing sits at the
    /// hook's path: an existing file is never overwritten this way.
    func rewiring(remembered: Set<HookHost>, exists: (String) -> Bool) -> HostAdapterInstallationSnapshot {
        func lift(_ installation: HostAdapterInstallation) -> HostAdapterInstallation {
            guard case .missing(let path) = installation, remembered.contains(path.host),
                  exists(path.destination) == false
            else { return installation }
            return .absentFile(path)
        }
        var copy = self
        copy.grok = lift(grok)
        copy.pi = lift(pi)
        copy.openCode = lift(openCode)
        copy.claude = lift(claude)
        copy.openClaw = lift(openClaw)
        copy.hermes = lift(hermes)
        copy.codex = lift(codex)
        copy.cursor = lift(cursor)
        copy.antigravity = lift(antigravity)
        copy.muse = lift(muse)
        return copy
    }

    /// Returns the full installation record for `host`.
    func installation(for host: HookHost) -> HostAdapterInstallation {
        switch host {
        case .grok:
            grok
        case .pi:
            pi
        case .opencode:
            openCode
        case .claude:
            claude
        case .openclaw:
            openClaw
        case .hermes:
            hermes
        case .codex:
            codex
        case .cursor:
            cursor
        case .antigravity:
            antigravity
        case .muse:
            muse
        }
    }
}

extension HostAdapterInstallation {
    /// Inspects every owned Host adapter path under `paths` without mutating the filesystem.
    static func inspect(
        paths: OwnedPaths,
        pathEntries: [String],
        fileManager: FileManager
    ) throws -> HostAdapterInstallationSnapshot {
        let codexHooksJSON = fileManager.contents(atPath: paths.codexHooksJSON)
        return HostAdapterInstallationSnapshot(
            grok: try inspect(
                path: paths.hostAdapter(for: .grok),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            pi: try inspect(
                path: paths.hostAdapter(for: .pi),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            openCode: try inspect(
                path: paths.hostAdapter(for: .opencode),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            claude: try inspect(
                path: paths.hostAdapter(for: .claude),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            openClaw: try inspect(
                path: paths.hostAdapter(for: .openclaw),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            hermes: try inspect(
                path: paths.hostAdapter(for: .hermes),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            codex: try inspect(
                path: paths.hostAdapter(for: .codex),
                pathEntries: pathEntries,
                fileManager: fileManager
            ).registered(inCodexHooks: codexHooksJSON),
            cursor: try inspect(
                path: paths.hostAdapter(for: .cursor),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            antigravity: try inspect(
                path: paths.hostAdapter(for: .antigravity),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            muse: try inspect(
                path: paths.hostAdapter(for: .muse),
                pathEntries: pathEntries,
                fileManager: fileManager
            ),
            codexHooksJSON: codexHooksJSON,
            cursorHooksJSON: fileManager.contents(atPath: paths.cursorHooksJSON)
        )
    }

    /// Codex asks rv only about the tools `hooks.json` names. A file that
    /// names the shell and not the file tool, from an earlier rv or cut
    /// since, needs setup as a missing hook does.
    private func registered(inCodexHooks hooks: Data?) -> HostAdapterInstallation {
        guard case .wired(let path, let data) = self, let hooks, HostWiring.isCodexShellOnly(hooks) else { return self }
        return .broken(path: path, existingData: data)
    }

    private static func inspect(
        path: OwnedHostAdapterPath,
        pathEntries: [String],
        fileManager: FileManager
    ) throws -> HostAdapterInstallation {
        if path.host == .claude {
            return try inspectHookMerge(
                path: path,
                pathEntries: pathEntries,
                fileManager: fileManager,
                descriptor: ClaudeSettingsMerge.mergeDescriptor
            )
        }
        if path.host == .antigravity {
            return try inspectHookMerge(
                path: path,
                pathEntries: pathEntries,
                fileManager: fileManager,
                descriptor: AntigravityHooksMerge.mergeDescriptor
            )
        }
        if path.host == .muse {
            return try inspectMuse(path: path, pathEntries: pathEntries, fileManager: fileManager)
        }
        return try inspectExclusive(path: path, pathEntries: pathEntries, fileManager: fileManager)
    }

    /// Inspects the Muse owned-file × settings-key pair. Installed means the
    /// owned hooks file matches the current template AND `managed_hooks_path`
    /// points at it; either half missing means repair, and unmergeable or
    /// foreign-keyed settings mean occupied (setup skips, never writes).
    private static func inspectMuse(
        path: OwnedHostAdapterPath,
        pathEntries: [String],
        fileManager: FileManager
    ) throws -> HostAdapterInstallation {
        guard isDetected(path, pathEntries: pathEntries, fileManager: fileManager) else {
            return .missing(path)
        }
        let settingsPath = MuseSettingsMerge.settingsPath(hooksPath: path.destination)
        if (try? fileManager.destinationOfSymbolicLink(atPath: path.destination)) != nil {
            return .occupied(path)
        }
        if (try? fileManager.destinationOfSymbolicLink(atPath: settingsPath)) != nil {
            return .occupied(path)
        }
        switch MuseSettingsMerge.inspect(
            fileManager.contents(atPath: settingsPath),
            hooksPath: path.destination
        ) {
        case .unmergeable, .foreignKey:
            return .occupied(path)
        case .missingKey:
            return try inspectMuseOwnedFile(path: path, keyMissing: true, fileManager: fileManager)
        case .ours:
            return try inspectMuseOwnedFile(path: path, keyMissing: false, fileManager: fileManager)
        }
    }

    /// Owned-file half of the Muse cross-check. A missing key downgrades
    /// current-but-unpointed files to repair (`.broken`); everything else
    /// follows exclusive-file semantics.
    private static func inspectMuseOwnedFile(
        path: OwnedHostAdapterPath,
        keyMissing: Bool,
        fileManager: FileManager
    ) throws -> HostAdapterInstallation {
        guard fileManager.fileExists(atPath: path.destination) else {
            return .absentFile(path)
        }
        guard let data = fileManager.contents(atPath: path.destination),
              let text = String(data: data, encoding: .utf8)
        else {
            return .occupied(path)
        }
        let adapter = try HostAdapterResources.load(for: path.host)
        guard let bakedRvPath = adapter.bakedRvPath(in: text) else {
            return .occupied(path)
        }
        if keyMissing {
            return .broken(path: path, existingData: data)
        }
        if isWiredMissPath(bakedRvPath: bakedRvPath, fileManager: fileManager) {
            return .wired(path: path, existingData: data)
        }
        return .broken(path: path, existingData: data)
    }

    /// Inspects a hook-merge host (Claude/Antigravity) through the shared
    /// merge/inspect policy for its descriptor.
    private static func inspectHookMerge(
        path: OwnedHostAdapterPath,
        pathEntries: [String],
        fileManager: FileManager,
        descriptor: SettingsMergeDescriptor
    ) throws -> HostAdapterInstallation {
        guard isDetected(path, pathEntries: pathEntries, fileManager: fileManager) else {
            return .missing(path)
        }
        if (try? fileManager.destinationOfSymbolicLink(atPath: path.destination)) != nil {
            return .occupied(path)
        }
        guard fileManager.fileExists(atPath: path.destination) else {
            return .absentFile(path)
        }
        guard let data = fileManager.contents(atPath: path.destination) else {
            return .occupied(path)
        }

        switch SettingsMergePolicy.inspectionState(of: data, descriptor: descriptor) {
        case .absentFile:
            return .absentFile(path)
        case .occupied:
            return .occupied(path)
        case .outdated:
            return .broken(path: path, existingData: data)
        case .wired(let bakedPath):
            if isWiredMissPath(bakedRvPath: bakedPath, fileManager: fileManager) {
                return .wired(path: path, existingData: data)
            }
            return .broken(path: path, existingData: data)
        }
    }

    /// Hosts whose adapter is a program rv writes whole (never a config
    /// another tool also edits, like Grok's hooks JSON).
    private static let wholeProgramHosts: Set<HookHost> = [.pi, .opencode, .openclaw, .hermes, .codex, .cursor]

    private static func inspectExclusive(
        path: OwnedHostAdapterPath,
        pathEntries: [String],
        fileManager: FileManager
    ) throws -> HostAdapterInstallation {
        guard isDetected(path, pathEntries: pathEntries, fileManager: fileManager) else {
            return .missing(path)
        }
        if (try? fileManager.destinationOfSymbolicLink(atPath: path.destination)) != nil {
            return .occupied(path)
        }
        guard fileManager.fileExists(atPath: path.destination) else {
            return .absentFile(path)
        }
        guard let data = fileManager.contents(atPath: path.destination),
              let text = String(data: data, encoding: .utf8)
        else {
            return .occupied(path)
        }

        let adapter = try HostAdapterResources.load(for: path.host)
        guard let bakedRvPath = adapter.bakedRvPath(in: text) else {
            // An earlier rv's adapter (its template has changed since) is
            // rv's own. It still guards while its rv runs, so it reads as
            // wired (doctor's proof calls test it for real) and setup
            // refreshes it to this rv's template; with its rv gone it needs
            // repair. Only a file without rv's line is another tool's.
            if wholeProgramHosts.contains(path.host), let earlier = adapter.earlierRvPath(in: text) {
                return isWiredMissPath(bakedRvPath: earlier, fileManager: fileManager)
                    ? .wired(path: path, existingData: data)
                    : .broken(path: path, existingData: data)
            }
            return .occupied(path)
        }
        if isWiredMissPath(bakedRvPath: bakedRvPath, fileManager: fileManager) {
            return .wired(path: path, existingData: data)
        }
        return .broken(path: path, existingData: data)
    }

    /// Baked `rv` is executable and sibling `rv-cli` is executable next to it.
    private static func isWiredMissPath(bakedRvPath: String, fileManager: FileManager) -> Bool {
        bakedRvPath.isEmpty == false
            && bakedRvPath.hasPrefix("/")
            && fileManager.isExecutableFile(atPath: bakedRvPath)
            && fileManager.isExecutableFile(atPath: siblingRvCli(nextTo: bakedRvPath))
    }

    private static func siblingRvCli(nextTo rvPath: String) -> String {
        (rvPath as NSString).deletingLastPathComponent + "/rv-cli"
    }

    private static func isDetected(
        _ path: OwnedHostAdapterPath,
        pathEntries: [String],
        fileManager: FileManager
    ) -> Bool {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: path.detectionDirectory, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return true
        }
        return pathEntries.contains { entry in
            fileManager.isExecutableFile(atPath: entry + "/" + path.executableName)
        }
    }
}
