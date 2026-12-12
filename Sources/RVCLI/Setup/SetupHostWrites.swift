import Foundation
import RVDomain
import RVHooks

extension SetupRun {
    static func writeHost(
        _ host: HookHost,
        existingData: Data?,
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) -> Bool {
        try writeArtifacts(
            HostArtifacts.attach(
                host: host,
                layout: layout,
                existingData: existingData,
                forceClear: false
            ),
            existingData: existingData,
            env: env,
            layout: layout,
            files: files
        )
    }

    /// Executes adapter + companion writes already named on the plan step.
    static func writeArtifacts(
        _ write: HostAttachWrite,
        existingData: Data?,
        env: SetupEnvironment,
        layout: OwnedPaths,
        files: FileOps
    ) throws(SetupError) -> Bool {
        // Before any write: a host whose interpreter does not resolve keeps
        // whatever it had.
        let interpreter = try hookInterpreter(for: write.host, env: env)
        let wroteAdapter: Bool
        switch write.adapter {
        case .claudeSettingsMerge(let force):
            wroteAdapter = try writeClaudeSettings(
                path: write.destination,
                rvPath: env.rvPath,
                interpreter: interpreter ?? "",
                existingData: existingData,
                force: force,
                files: files
            )
        case .antigravityHooksMerge(let force):
            wroteAdapter = try writeAntigravityHooks(
                path: write.destination,
                rvPath: env.rvPath,
                interpreter: interpreter ?? "",
                existingData: existingData,
                force: force,
                files: files
            )
        case .writeOwnedRendered, .applyGrokThenWriteOwned:
            wroteAdapter = try writeOwnedHost(
                write,
                existingData: existingData,
                env: env,
                files: files
            )
        }
        do {
            let wroteCompanions = try writeCompanions(
                write.companions,
                host: write.host,
                interpreter: interpreter,
                rvPath: env.rvPath,
                layout: layout,
                files: files
            )
            return wroteAdapter || wroteCompanions
        } catch {
            throw SetupError.hostHookWriteFailed(write.host)
        }
    }

    /// The absolute interpreter this host's hook command bakes, nil for a
    /// host that starts none. A Python host whose interpreter does not
    /// resolve is not wired: its hook would fail open.
    private static func hookInterpreter(for host: HookHost, env: SetupEnvironment) throws(SetupError) -> String? {
        guard let name = AdapterRuntime.interpreter(for: host) else { return nil }
        guard let path = env.resolveInterpreter(name), path.hasPrefix("/") else {
            throw SetupError.hostHookWriteFailed(host)
        }
        return path
    }

    private static func writeOwnedHost(
        _ write: HostAttachWrite,
        existingData: Data?,
        env: SetupEnvironment,
        files: FileOps
    ) throws(SetupError) -> Bool {
        let adapter: HostAdapterResource
        do {
            adapter = try HostAdapterResources.load(for: write.host)
        } catch {
            throw SetupError(adapterResourceFailure: error)
        }
        do {
            if case .applyGrokThenWriteOwned = write.adapter {
                let applied = HostWiring.applyGrok(
                    existing: existingData,
                    rendered: Data(adapter.rendered(rvPath: env.rvPath).utf8)
                )
                guard let contents = String(data: applied.data, encoding: .utf8) else {
                    throw SetupError.hostHookWriteFailed(.grok)
                }
                return try writeOwned(
                    path: write.destination,
                    contents: contents,
                    existingData: existingData,
                    files: files
                )
            }
            return try writeOwned(
                path: write.destination,
                contents: adapter.rendered(rvPath: env.rvPath),
                existingData: existingData,
                files: files
            )
        } catch {
            throw SetupError.hostHookWriteFailed(write.host)
        }
    }

    private static func writeCompanions(
        _ companions: [HostCompanionWrite],
        host: HookHost,
        interpreter: String?,
        rvPath: String,
        layout: OwnedPaths,
        files: FileOps
    ) throws -> Bool {
        var wroteAny = false
        for companion in companions {
            let wrote: Bool
            switch companion {
            case .pluginManifest(let path):
                let pluginJSON = try HostAdapterResources.loadPluginManifest(for: host)
                wrote = try writeOwned(
                    path: path,
                    contents: pluginJSON,
                    existingData: files.readData(path),
                    files: files
                )
            case .packageManifest(let path):
                let packageJSON = try HostAdapterResources.loadPackageManifest(for: host)
                wrote = try writeOwned(
                    path: path,
                    contents: packageJSON,
                    existingData: files.readData(path),
                    files: files
                )
            case .openCodeTuiPlugin(let path):
                let tui = try HostAdapterResources.loadOpenCodeTuiPlugin()
                wrote = try writeOwned(
                    path: path,
                    contents: tui,
                    existingData: files.readData(path),
                    files: files
                )
            case .openCodeAskPackage:
                wrote = try writeOpenCodeTuiAskPackage(layout: layout, files: files)
            case .openCodeTuiPart(let directory):
                var any = false
                for (name, contents) in try OpenCodeTuiPart.contents() {
                    let path = directory + "/" + name
                    if try writeOwned(path: path, contents: contents, existingData: files.readData(path), files: files) {
                        any = true
                    }
                }
                wrote = any
            case .codexHooksJSON(let adapterPath, let hooksPath):
                guard let interpreter else { throw SetupError.hostHookWriteFailed(host) }
                wrote = try writeCodexHooksJSON(
                    interpreter: interpreter,
                    adapterPath: adapterPath,
                    hooksPath: hooksPath,
                    files: files
                )
            case .cursorHooksJSON(let adapterPath, let hooksPath):
                guard let interpreter else { throw SetupError.hostHookWriteFailed(host) }
                wrote = try writeCursorHooksJSON(
                    interpreter: interpreter,
                    adapterPath: adapterPath,
                    hooksPath: hooksPath,
                    files: files
                )
            case .museSettingsKey(let settingsPath, let hooksPath):
                wrote = try writeMuseSettingsKey(
                    settingsPath: settingsPath,
                    hooksPath: hooksPath,
                    files: files
                )
            case .piHostContext(let path):
                wrote = try writeOwned(
                    path: path,
                    contents: PiPackage.hostContext(rvBinary: rvPath),
                    existingData: files.readData(path),
                    files: files
                )
            case .retireLegacyPiGuard(let path):
                // Only rv's own old guard; a foreign file there stays.
                wrote = PiLegacyGuard.isRVs(files.readData(path))
                if wrote {
                    files.removeFile(atPath: path)
                }
            }
            if wrote {
                wroteAny = true
            }
        }
        return wroteAny
    }

    private static func writeOpenCodeTuiAskPackage(layout: OwnedPaths, files: FileOps) throws -> Bool {
        let packageJSONPath = layout.openCodeTuiAskPackage + "/package.json"
        let tuiPath = layout.openCodeTuiAskPackage + "/tui.js"
        let wrotePackage = try writeOwned(
            path: packageJSONPath,
            contents: OpenCodeTuiAskPackage.packageJSON,
            existingData: files.readData(packageJSONPath),
            files: files
        )
        let wroteTui = try writeOwned(
            path: tuiPath,
            contents: OpenCodeTuiAskPackage.tuiJS,
            existingData: files.readData(tuiPath),
            files: files
        )
        var wroteConfig = false
        do {
            let merged = try OpenCodeConfigMerge.merge(
                existingData: files.readData(layout.openCodeConfig),
                pluginPath: layout.openCodeTuiAskPackage
            )
            if merged.wrote {
                try files.writeData(merged.data, to: layout.openCodeConfig)
                wroteConfig = true
            }
        } catch OpenCodeConfigMergeError.invalidJSON {
            // Foreign / broken config stays; globbed server() plugin still loads.
        }
        return wrotePackage || wroteTui || wroteConfig
    }

    static func stripOpenCodeAskPlugin(layout: OwnedPaths, files: FileOps) throws(SetupError) {
        guard let existing = files.readData(layout.openCodeConfig) else {
            return
        }
        let next: Data?
        do {
            next = try OpenCodeConfigMerge.strip(
                existingData: existing,
                pluginPath: layout.openCodeTuiAskPackage
            )
        } catch OpenCodeConfigMergeError.invalidJSON {
            return
        } catch {
            throw SetupError.hostHookWriteFailed(.opencode)
        }
        do {
            if let next {
                if next != existing {
                    try files.writeData(next, to: layout.openCodeConfig)
                }
            } else {
                files.removeFile(atPath: layout.openCodeConfig)
            }
        } catch {
            throw SetupError.hostHookWriteFailed(.opencode)
        }
    }

    /// Merges the Codex PreToolUse registration for `adapterPath` into `hooks.json`.
    private static func writeCodexHooksJSON(
        interpreter: String,
        adapterPath: String,
        hooksPath: String,
        files: FileOps
    ) throws(SetupError) -> Bool {
        if files.isSymbolicLink(hooksPath) {
            throw SetupError.hostHookWriteFailed(.codex)
        }
        let merged: (data: Data, wrote: Bool)
        do {
            merged = try CodexHooksMerge.merge(
                existingData: files.readData(hooksPath),
                interpreter: interpreter,
                adapterPath: adapterPath
            )
        } catch {
            throw SetupError.hostHookWriteFailed(.codex)
        }
        if merged.wrote == false {
            return false
        }
        do {
            try files.writeData(merged.data, to: hooksPath)
        } catch {
            throw SetupError.hostHookWriteFailed(.codex)
        }
        return true
    }

    /// Merges the Cursor beforeShellExecution registration for `adapterPath` into `hooks.json`.
    private static func writeCursorHooksJSON(
        interpreter: String,
        adapterPath: String,
        hooksPath: String,
        files: FileOps
    ) throws(SetupError) -> Bool {
        if files.isSymbolicLink(hooksPath) {
            throw SetupError.hostHookWriteFailed(.cursor)
        }
        let merged: (data: Data, wrote: Bool)
        do {
            let applied = try HostWiring.applyCursor(
                existing: files.readData(hooksPath),
                interpreter: interpreter,
                adapterPath: adapterPath
            )
            merged = (applied.data, applied.wrote)
        } catch {
            throw SetupError.hostHookWriteFailed(.cursor)
        }
        if merged.wrote == false {
            return false
        }
        do {
            try files.writeData(merged.data, to: hooksPath)
        } catch {
            throw SetupError.hostHookWriteFailed(.cursor)
        }
        return true
    }

    /// Merges the Muse `managed_hooks_path` key for `hooksPath` into `settings.json`.
    /// Missing / malformed / foreign-keyed settings merge to `wrote: false`
    /// (inspect gates those states to occupied; the key is never seeded or
    /// overwritten). Only a symlinked settings file fails the run.
    private static func writeMuseSettingsKey(
        settingsPath: String,
        hooksPath: String,
        files: FileOps
    ) throws(SetupError) -> Bool {
        if files.isSymbolicLink(settingsPath) {
            throw SetupError.hostHookWriteFailed(.muse)
        }
        let merged = MuseSettingsMerge.merge(
            existingData: files.readData(settingsPath),
            hooksPath: hooksPath
        )
        if merged.wrote == false {
            return false
        }
        do {
            try files.writeData(merged.data, to: settingsPath)
        } catch {
            throw SetupError.hostHookWriteFailed(.muse)
        }
        return true
    }

    /// Writes the exclusive Claude adapter and settings merge. Returns whether a write occurred.
    static func writeClaudeSettings(
        path: String,
        rvPath: String,
        interpreter: String,
        existingData: Data?,
        force: Bool,
        files: FileOps
    ) throws(SetupError) -> Bool {
        try writeHookMerge(
            host: .claude,
            path: path,
            rvPath: rvPath,
            existingData: existingData,
            force: force,
            files: files,
            adapterPath: ClaudeSettingsMerge.adapterPath(settingsPath: path),
            apply: { existing, rvPath, adapterPath, force in
                let applied = try HostWiring.applyClaude(
                    existing: existing,
                    rvPath: rvPath,
                    interpreter: interpreter,
                    adapterPath: adapterPath,
                    force: force
                )
                return (applied.data, applied.wrote)
            },
            isOccupiedWithoutForce: { ($0 as? ClaudeSettingsMergeError) == .occupiedWithoutForce }
        )
    }

    /// Writes the exclusive Antigravity adapter and hooks merge. Returns whether a write occurred.
    static func writeAntigravityHooks(
        path: String,
        rvPath: String,
        interpreter: String,
        existingData: Data?,
        force: Bool,
        files: FileOps
    ) throws(SetupError) -> Bool {
        try writeHookMerge(
            host: .antigravity,
            path: path,
            rvPath: rvPath,
            existingData: existingData,
            force: force,
            files: files,
            adapterPath: AntigravityHooksMerge.adapterPath(hooksPath: path),
            apply: { existing, rvPath, adapterPath, force in
                let applied = try HostWiring.applyAntigravity(
                    existing: existing,
                    rvPath: rvPath,
                    interpreter: interpreter,
                    adapterPath: adapterPath,
                    force: force
                )
                return (applied.data, applied.wrote)
            },
            isOccupiedWithoutForce: {
                ($0 as? AntigravityHooksMergeError) == .occupiedWithoutForce
            }
        )
    }

    /// Shared exclusive-adapter + hooks-merge write for the hook-merge hosts.
    /// `apply` runs the host merge; `isOccupiedWithoutForce` recognizes the
    /// host's occupied error so it maps to the force hint instead of a
    /// generic write failure. Returns whether a write occurred.
    private static func writeHookMerge(
        host: HookHost,
        path: String,
        rvPath: String,
        existingData: Data?,
        force: Bool,
        files: FileOps,
        adapterPath: String,
        apply: (
            _ existing: Data?,
            _ rvPath: String,
            _ adapterPath: String,
            _ force: Bool
        ) throws -> (data: Data, wrote: Bool),
        isOccupiedWithoutForce: (_ error: any Error) -> Bool
    ) throws(SetupError) -> Bool {
        if files.isSymbolicLink(path) {
            return false
        }
        if files.isSymbolicLink(adapterPath) {
            throw SetupError.hostHookWriteFailed(host)
        }
        let adapter: HostAdapterResource
        do {
            adapter = try HostAdapterResources.load(for: host)
        } catch {
            throw SetupError(adapterResourceFailure: error)
        }
        let wroteAdapter: Bool
        do {
            wroteAdapter = try writeOwned(
                path: adapterPath,
                contents: adapter.rendered(rvPath: rvPath),
                existingData: files.readData(adapterPath),
                files: files
            )
        } catch {
            throw SetupError.hostHookWriteFailed(host)
        }
        let merged: (data: Data, wrote: Bool)
        do {
            merged = try apply(existingData, rvPath, adapterPath, force)
        } catch {
            if isOccupiedWithoutForce(error) {
                throw SetupError.hostHookOccupiedNeedsForce(host)
            }
            throw SetupError.hostHookWriteFailed(host)
        }
        if merged.wrote == false {
            return wroteAdapter
        }
        do {
            try files.writeData(merged.data, to: path)
        } catch {
            throw SetupError.hostHookWriteFailed(host)
        }
        return true
    }

    /// Writes `contents` when missing or different. Returns whether a write occurred.
    private static func writeOwned(
        path: String,
        contents: String,
        existingData: Data?,
        files: FileOps
    ) throws -> Bool {
        let payload = Data(contents.utf8)
        if existingData == payload {
            return false
        }
        try files.write(contents, to: path)
        return true
    }
}
