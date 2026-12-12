import Foundation
import RVDomain

/// One host attach already named by the artifact table. The executor folds this;
/// it does not recover merge-vs-exclusive write policy from `HookHost`.
struct HostAttachWrite: Equatable, Sendable {
    var host: HookHost
    var destination: String
    var existing: HostExistingData
    var prelude: HostAttachPrelude
    var adapter: HostAdapterWrite
    var companions: [HostCompanionWrite]
    /// The rv agent skill this host loads (`AgentSkill`), written after the
    /// hook is wired; nil for a host with no user skill directory.
    var agentSkill: String? = nil
}

enum HostAttachPrelude: Equatable, Sendable {
    case none
    /// Occupied exclusive file: move it aside, then write with empty existing bytes.
    case backupAndClearOwnedPath
    /// Occupied merged-settings symlink (Claude/Antigravity): do not follow or replace; mark occupied.
    case occupiedIfDestinationSymlink
}

enum HostExistingData: Equatable, Sendable {
    case use(Data?)
    case useOrReread(Data?)
    case reread
    case noneAfterClear
}

enum HostAdapterWrite: Equatable, Sendable {
    case writeOwnedRendered
    case applyGrokThenWriteOwned
    case claudeSettingsMerge(force: Bool)
    case antigravityHooksMerge(force: Bool)
}

enum HostCompanionWrite: Equatable, Sendable {
    case pluginManifest(path: String)
    case packageManifest(path: String)
    case openCodeTuiPlugin(path: String)
    case openCodeAskPackage
    /// OpenCode 2's rv panel, footer, `/rv` and stop toasts: a plugin
    /// directory (`index.js` that does nothing, `tui.js`, `package.json`)
    /// beside `rv-guard.js`, which keeps the guard. OpenCode 1 loads files
    /// from `plugins/`, never directories, so it is untouched.
    case openCodeTuiPart(directory: String)
    case codexHooksJSON(adapterPath: String, hooksPath: String)
    case cursorHooksJSON(adapterPath: String, hooksPath: String)
    case museSettingsKey(settingsPath: String, hooksPath: String)
    /// Pi's `rv-context.json` (host mode, the rv binary setup baked).
    case piHostContext(path: String)
    /// Removes rv's old single-file Pi guard so Pi loads one rv guard.
    case retireLegacyPiGuard(path: String)
}

/// Inverse of one attach row. The executor folds this; it does not recover
/// OpenClaw-vs-Codex companion lists from `HookHost`.
struct HostDetachWrite: Equatable, Sendable {
    var host: HookHost
    var remove: [HostDetachOperation]
    var leaveOccupied: [HostDetachOperation]
    var alwaysEmptyDirectories: [String]
    var removedOnlyWhenChanged: Bool
}

enum HostDetachOperation: Equatable, Sendable {
    case removeFile(String)
    case removeClaudeRVHooks(String)
    case stripClaudeFingerprintLeavingOccupied(String)
    case removeAntigravityRVHooks(String)
    case stripAntigravityFingerprintLeavingOccupied(String)
    case removeCodexRVHooks(String)
    case removeCursorRVHooks(String)
    case removeMuseSettingsKey(settingsPath: String, hooksPath: String)
    case stripOpenCodeAskPlugin
    case removeEmptyDirectory(String)
    /// Removes the agent skill only when rv's seal still checks out.
    case removeAgentSkill(String)
    /// Removes rv's old single-file Pi guard when it is rv's (`PiLegacyGuard`).
    case removeLegacyPiGuard(String)
}

/// Exhaustive attach recipe for every `HookHost`. Adding a host is a new row here,
/// not a new branch in interpret or a per-host strategy type.
enum HostArtifacts {
    static func attach(
        host: HookHost,
        layout: OwnedPaths,
        existingData: Data?,
        forceClear: Bool
    ) -> HostAttachWrite {
        let destination = layout.hostAdapter(for: host).destination
        let row = row(for: host, destination: destination)
        let adapter: HostAdapterWrite
        switch row.kind {
        case .writeOwnedRendered:
            adapter = .writeOwnedRendered
        case .applyGrokThenWriteOwned:
            adapter = .applyGrokThenWriteOwned
        case .claudeSettingsMerge:
            adapter = .claudeSettingsMerge(force: forceClear)
        case .antigravityHooksMerge:
            adapter = .antigravityHooksMerge(force: forceClear)
        }
        if forceClear {
            let existing: HostExistingData
            switch row.forcePrelude {
            case .backupAndClearOwnedPath:
                existing = .noneAfterClear
            case .occupiedIfDestinationSymlink:
                existing = .reread
            case .none:
                existing = .use(existingData)
            }
            return HostAttachWrite(
                host: host,
                destination: destination,
                existing: existing,
                prelude: row.forcePrelude,
                adapter: adapter,
                companions: row.companions,
                agentSkill: layout.agentSkill(for: host)
            )
        }
        let existing: HostExistingData
        switch row.kind {
        case .claudeSettingsMerge, .antigravityHooksMerge:
            existing = .useOrReread(existingData)
        case .writeOwnedRendered, .applyGrokThenWriteOwned:
            existing = .use(existingData)
        }
        return HostAttachWrite(
            host: host,
            destination: destination,
            existing: existing,
            prelude: .none,
            adapter: adapter,
            companions: row.companions,
            agentSkill: layout.agentSkill(for: host)
        )
    }

    /// Inverse of `attach` for the same row. Adding a host still means one table row.
    static func detach(host: HookHost, layout: OwnedPaths) -> HostDetachWrite {
        let destination = layout.hostAdapter(for: host).destination
        let row = row(for: host, destination: destination)
        var remove: [HostDetachOperation] = []
        var leaveOccupied: [HostDetachOperation] = []
        let removedOnlyWhenChanged: Bool
        switch row.kind {
        case .writeOwnedRendered, .applyGrokThenWriteOwned:
            remove.append(.removeFile(destination))
            removedOnlyWhenChanged = false
        case .claudeSettingsMerge:
            remove.append(.removeClaudeRVHooks(destination))
            leaveOccupied.append(.stripClaudeFingerprintLeavingOccupied(destination))
            removedOnlyWhenChanged = true
        case .antigravityHooksMerge:
            remove.append(.removeAntigravityRVHooks(destination))
            leaveOccupied.append(.stripAntigravityFingerprintLeavingOccupied(destination))
            removedOnlyWhenChanged = true
        }
        for companion in row.companions {
            remove.append(contentsOf: invert(companion, layout: layout))
        }
        // The skill is ours whatever state the hook is in: an occupied
        // settings file does not make rv's sealed skill someone else's.
        if let skill = layout.agentSkill(for: host) {
            remove.append(.removeAgentSkill(skill))
            leaveOccupied.append(.removeAgentSkill(skill))
        }
        return HostDetachWrite(
            host: host,
            remove: remove,
            leaveOccupied: leaveOccupied,
            alwaysEmptyDirectories: row.emptyDirectories,
            removedOnlyWhenChanged: removedOnlyWhenChanged
        )
    }

    private static func invert(
        _ companion: HostCompanionWrite,
        layout: OwnedPaths
    ) -> [HostDetachOperation] {
        switch companion {
        case .pluginManifest(let path), .packageManifest(let path), .openCodeTuiPlugin(let path):
            return [.removeFile(path)]
        case .openCodeAskPackage:
            return [
                .removeFile(layout.openCodeTuiAskPackage + "/package.json"),
                .removeFile(layout.openCodeTuiAskPackage + "/tui.js"),
                .stripOpenCodeAskPlugin,
                .removeEmptyDirectory(layout.openCodeTuiAskPackage),
            ]
        case .openCodeTuiPart(let directory):
            return OpenCodeTuiPart.files.map { .removeFile(directory + "/" + $0) }
                + [.removeEmptyDirectory(directory)]
        case .codexHooksJSON(_, let hooksPath):
            return [.removeCodexRVHooks(hooksPath)]
        case .cursorHooksJSON(_, let hooksPath):
            return [.removeCursorRVHooks(hooksPath)]
        case .museSettingsKey(let settingsPath, let hooksPath):
            return [.removeMuseSettingsKey(settingsPath: settingsPath, hooksPath: hooksPath)]
        case .piHostContext(let path):
            return [.removeFile(path)]
        case .retireLegacyPiGuard(let path):
            return [.removeLegacyPiGuard(path)]
        }
    }

    private enum AdapterKind {
        case writeOwnedRendered
        case applyGrokThenWriteOwned
        case claudeSettingsMerge
        case antigravityHooksMerge
    }

    private struct Row {
        var kind: AdapterKind
        var companions: [HostCompanionWrite]
        var forcePrelude: HostAttachPrelude
        var emptyDirectories: [String]
    }

    private static func row(for host: HookHost, destination: String) -> Row {
        let directory = (destination as NSString).deletingLastPathComponent
        switch host {
        case .grok:
            return Row(
                kind: .applyGrokThenWriteOwned,
                companions: [],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: []
            )
        case .pi:
            // The rv package folder: index.ts (the adapter), package.json,
            // rv-context.json; the old single-file guard goes.
            return Row(
                kind: .writeOwnedRendered,
                companions: [
                    .packageManifest(path: directory + "/" + PiPackage.manifestFileName),
                    .piHostContext(path: directory + "/" + PiPackage.contextFileName),
                    .retireLegacyPiGuard(
                        path: (directory as NSString).deletingLastPathComponent + "/rv-guard.ts"
                    ),
                ],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: [directory]
            )
        case .opencode:
            return Row(
                kind: .writeOwnedRendered,
                companions: [
                    .openCodeTuiPlugin(path: directory + "/rv-guard-tui.js"),
                    .openCodeAskPackage,
                    .openCodeTuiPart(directory: directory + "/" + OpenCodeTuiPart.directoryName),
                ],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: []
            )
        case .claude:
            return Row(
                kind: .claudeSettingsMerge,
                companions: [],
                forcePrelude: .occupiedIfDestinationSymlink,
                emptyDirectories: []
            )
        case .openclaw:
            return Row(
                kind: .writeOwnedRendered,
                companions: [
                    .pluginManifest(path: directory + "/openclaw.plugin.json"),
                    .packageManifest(path: directory + "/package.json"),
                ],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: [directory]
            )
        case .hermes:
            return Row(
                kind: .writeOwnedRendered,
                companions: [
                    .pluginManifest(path: directory + "/plugin.yaml"),
                ],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: [directory]
            )
        case .codex:
            return Row(
                kind: .writeOwnedRendered,
                companions: [
                    .codexHooksJSON(
                        adapterPath: directory + "/rv-guard.py",
                        hooksPath: (directory as NSString).deletingLastPathComponent + "/hooks.json"
                    ),
                ],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: [directory]
            )
        case .cursor:
            return Row(
                kind: .writeOwnedRendered,
                companions: [
                    .cursorHooksJSON(
                        adapterPath: directory + "/rv-guard.py",
                        hooksPath: (directory as NSString).deletingLastPathComponent + "/hooks.json"
                    ),
                ],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: [directory]
            )
        case .antigravity:
            return Row(
                kind: .antigravityHooksMerge,
                companions: [],
                forcePrelude: .occupiedIfDestinationSymlink,
                emptyDirectories: []
            )
        case .muse:
            return Row(
                kind: .writeOwnedRendered,
                companions: [
                    .museSettingsKey(
                        settingsPath: directory + "/settings.json",
                        hooksPath: destination
                    ),
                ],
                forcePrelude: .backupAndClearOwnedPath,
                emptyDirectories: []
            )
        }
    }
}
