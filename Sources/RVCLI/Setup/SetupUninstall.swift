import Foundation
import RVAnalytics
import RVDomain
import RVHistory
import RVHooks
import RVIsolation
import RVMCP
import RVPolicy
import RVPresentation
import RVSecrets

/// Watches uninstall's phases so a screen can paint each as it runs.
protocol UninstallPhases {
    mutating func agentsStarting()
    /// nil: taking the hooks off failed (the error follows).
    mutating func agentsEnded(_ removed: Set<HookHost>?)
    mutating func serviceStarting()
    /// `judge`: the judge pool's agent was stopped too. nil: it failed.
    mutating func serviceEnded(judge: Bool?)
    mutating func removingStarting()
    /// rv's files are gone (before the PATH line is taken out).
    mutating func filesRemoved(bin: String, home: String)
    mutating func pathLinesStarting()
    mutating func pathLinesEnded(removed: [String], kept: [String], home: String)
}

struct QuietUninstallPhases: UninstallPhases {
    mutating func agentsStarting() {}
    mutating func agentsEnded(_ removed: Set<HookHost>?) {}
    mutating func serviceStarting() {}
    mutating func serviceEnded(judge: Bool?) {}
    mutating func removingStarting() {}
    mutating func filesRemoved(bin: String, home: String) {}
    mutating func pathLinesStarting() {}
    mutating func pathLinesEnded(removed: [String], kept: [String], home: String) {}
}

/// What `uninstallPerform` did.
struct UninstallPerformed {
    var text: String
    var emitted: Bool
    var leftovers: UninstallLeftovers
    var ownedPathStillExists: Bool
    var removedHosts: Set<HookHost> = []
    /// Shell files whose `# added by rv installer` PATH line went.
    var pathLinesRemoved: [String] = []
    /// Shell files that still hold it (a link, or unwritable).
    var pathLinesKept: [String] = []
    /// Git hooks that still hold rv's block.
    var gitHooksKept: [String] = []
    /// What the robot line is made from.
    var report: UninstallReport?
}

extension SetupRun {
    /// `servicesStopped`: an earlier pass in this run stopped them (the
    /// purge that follows a plain uninstall), so they are not booted out
    /// again.
    static func uninstallPerform<Phases: UninstallPhases>(
        _ env: SetupEnvironment,
        removeModels: Bool = false,
        purge: Bool = false,
        servicesStopped: Bool = false,
        appearance: CLIAppearance,
        clock: any SetupCeremonyClock,
        animate: Bool,
        write: ((String) -> Void)?,
        phases: inout Phases
    ) throws(SetupError) -> UninstallPerformed {
        let files = FileOps(fileManager: env.fileManager)
        let layout = OwnedPaths(home: env.home)
        let installations = try inspectInstallations(layout: layout, env: env)
        phases.agentsStarting()
        let detached: UninstallHostResult
        do {
            detached = try HostLifecycle.detach(
                installations: installations,
                env: env,
                layout: layout,
                files: files
            )
        } catch {
            phases.agentsEnded(nil)
            throw error
        }
        phases.agentsEnded(detached.removedHosts)
        let removedHosts = detached.removedHosts
        let occupiedHosts = detached.occupiedHosts
        var removedPaths = detached.removedPaths

        let servicePath = evaluateServicePath(layout: layout, supervisor: env.supervisor)
        let launchAgentExisted = files.fileExists(servicePath)
        let custodianAgentExisted = files.fileExists(layout.custodianLaunchAgent)
        let judgeAgentExisted = files.fileExists(layout.judgeLaunchAgent)
        let auditForwardAgentExisted = files.fileExists(layout.auditForwardLaunchAgent)

        // Stop the service before deleting anything it runs from: a failed
        // bootout must leave a whole install (rv, rvd, packs) behind, never
        // a running rvd whose binaries are half gone.
        if servicesStopped == false {
            AgentWatch.stop(env: env)
            stopKeeperAgent(env: env, layout: layout, files: files)
            stopAuditForwardTimer(env: env, layout: layout, files: files)
            phases.serviceStarting()
            do {
                try stopServices(
                    env: env,
                    custodianAgentExisted: custodianAgentExisted,
                    judgeAgentExisted: judgeAgentExisted,
                    auditForwardAgentExisted: auditForwardAgentExisted
                )
            } catch {
                phases.serviceEnded(judge: nil)
                throw error
            }
            phases.serviceEnded(judge: judgeAgentExisted)
        }
        phases.removingStarting()

        // Before the record that names them can go with the config dir.
        let gitHooksKept = takeBackGitHooks(configDirectory: layout.configDirectory)

        // --purge decides on every directory it would enter before touching
        // anything (`purgeRefusal`). A config dir it refuses is not entered,
        // and the values its secrets.json names are not deleted. A plain
        // uninstall removes its listed config files as it always has.
        let home = layout.home.rawValue
        let configRefusal = purgeRefusal(layout.configDirectory, home: home, files: files)
        let entersConfig = purge == false || configRefusal == nil
        let dataDirectories = ownedDataDirectories(layout: layout, env: env).map { path in
            (
                path: path,
                refusal: purgeRefusal(path, home: home, files: files)
                    ?? (env.runtimeSocketDirectories.contains(path)
                        ? runtimeDirectoryRefusal(path, files: files) : nil)
            )
        }

        // The definitions are how the stored values are found, so under
        // --purge the values go before secrets.json does. A value that
        // cannot be deleted is reported and fails the command once the rest
        // is done; it never stops hooks, service and binaries going.
        let configDir = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        let deletesSecrets = purge && configRefusal == nil
        var storedSecrets: [String] = []
        var secretsUnreadable: String?
        switch SecretsConfiguration.load(configDirectory: configDir) {
        case .success(let configuration):
            let names = rvStoredSecretNames(configuration)
            storedSecrets = deletesSecrets ? purgeStoredSecrets(names, keychain: env.secretKeychain) : names
        case .failure(let error):
            secretsUnreadable = error.message
        }
        // OAuth tokens `rv mcp connect` kept in the Keychain or the keyring.
        // The files that name them stay while a token could not be deleted.
        let oauthServers = env.mcpOAuthItems.map {
            oauthServers(in: $0, configDirectory: layout.configDirectory, files: files)
        } ?? []
        let storedOAuthServers = deletesSecrets
            ? purgeOAuthTokens(oauthServers, reachable: env.mcpOAuthItemsReachable, keychain: env.secretKeychain)
            : oauthServers
        let purgedData = purge
            && ((configRefusal == nil && keptConfigEntries(layout: layout, files: files).isEmpty == false)
                || dataDirectories.contains { $0.refusal == nil && ownedPathPresent($0.path, files: files) })

        let bin = layout.localBinDirectory
        let binPaths = InstallManifest.ownedBinPaths(
            binDirectory: bin,
            recordedLibraries: InstallManifest.recordedLibraries(binDirectory: bin, fileManager: env.fileManager)
        )
        let binariesExisted = binPaths.contains { files.fileExists($0) } || files.fileExists(layout.approvalsApp)
        removedPaths.append(
            contentsOf: [
                servicePath, layout.custodianLaunchAgent, layout.judgeLaunchAgent, layout.auditForwardLaunchAgent,
            ]
        )
        removedPaths.append(contentsOf: [keeperLaunchAgent(layout)] + keeperSystemdUnits(layout) + layout.auditForwardUnits)
        removedPaths.append(contentsOf: binPaths)
        removedPaths.append(contentsOf: AgentWatch.ownedFiles(layout: layout))
        removedPaths.append(layout.approvalsApp)
        if entersConfig {
            // Hooks are detached and rvd is stopped: with rv gone, "rvd never
            // ran here" is true again, so a reinstall starts like a fresh one.
            removedPaths.append(layout.rvdStateMarker)
            // rv took its hooks off: no agent is guarded, nothing is "lost".
            removedPaths.append(GuardedAgents.path(layout: layout))
        }
        if (removeModels || purge) && entersConfig {
            removedPaths.append(layout.modelsDirectory)
        }

        var configArtifacts: [URL] = []
        if entersConfig {
            configArtifacts =
                AnalyticsPaths(configDirectory: configDir).uninstallArtifacts
                + RVPolicyPaths.uninstallArtifacts(inConfigDir: configDir)
                + RVPolicyPaths.repoRevisionLogs(inConfigDir: configDir)
                + DenialLedgerPaths(configDirectory: configDir).uninstallArtifacts
        }
        let configExisted = configArtifacts.contains { files.fileExists($0.path) }
        for artifact in configArtifacts {
            removedPaths.append(artifact.path)
        }

        for path in removedPaths {
            files.removeFile(atPath: path)
        }
        phases.filesRemoved(bin: bin, home: home)
        phases.pathLinesStarting()
        let pathLines = InstallerPathLine.remove(home: env.home.rawValue, environment: env.shellEnvironment, files: files)
        phases.pathLinesEnded(removed: pathLines.removed, kept: pathLines.kept, home: home)
        var keptWork: [ProjectCopyLeft] = []
        if purge {
            if configRefusal == nil {
                // secrets.json stays while it names a value still stored.
                var keep: Set<String> = storedSecrets.isEmpty && secretsUnreadable == nil
                    ? [] : [SecretsConfiguration.fileName]
                if storedOAuthServers.isEmpty == false {
                    keep.insert(MCPOAuthTokenStore.directoryName)
                }
                // Work a box did, and only there. Nobody has seen it.
                keptWork = ProjectCopiesLeft.find(configurationDirectory: configDir)
                if keptWork.isEmpty == false { keep.insert(CageImagePlan.folderName) }
                purgeConfigDirectory(layout.configDirectory, keeping: keep, files: files)
                if let items = env.mcpOAuthItems, storedOAuthServers.isEmpty == false {
                    // Of that folder only the names: other servers' tokens
                    // may be in it as files.
                    purgeOAuthDirectory(
                        configDirectory: layout.configDirectory, keeping: storedOAuthServers, items: items, files: files)
                }
            }
            for directory in dataDirectories where directory.refusal == nil {
                removeOwnedPath(directory.path, files: files)
            }
        }
        if entersConfig {
            files.removeDirectoryIfEmpty(atPath: layout.configDirectory)
        }

        // Plain uninstall still removes its listed config files through a
        // link (as before --purge existed); the note only says --purge
        // would not.
        var refusedPaths: [UninstallLeftovers.RefusedPath] = []
        if let configRefusal {
            refusedPaths.append(.init(path: layout.configDirectory, reason: configRefusal))
        }
        for directory in dataDirectories {
            if let refusal = directory.refusal {
                refusedPaths.append(.init(path: directory.path, reason: refusal))
            }
        }
        let configEntries = entersConfig ? keptConfigEntries(layout: layout, files: files) : []
        // --purge: a config dir still there with nothing listed in it could
        // not be listed or removed; it is left, not purged.
        let configLeft = purge && entersConfig && configEntries.isEmpty
            && ownedPathPresent(layout.configDirectory, files: files)
        let leftovers = UninstallLeftovers(
            configDirectory: layout.configDirectory,
            configEntries: configEntries,
            otherPaths: (configLeft ? [layout.configDirectory] : [])
                + dataDirectories
                .filter { $0.refusal == nil && ownedPathPresent($0.path, files: files) }
                .map { $0.path },
            storedSecrets: storedSecrets,
            storedOAuthServers: storedOAuthServers,
            oauthItems: env.mcpOAuthItems,
            secretDeletesAttempted: deletesSecrets,
            secretsUnreadable: secretsUnreadable,
            refusedPaths: refusedPaths,
            keptWork: keptWork,
            custodianSystemPaths: env.custodianSystemPaths.filter { ownedPathPresent($0, files: files) },
            purged: purge
        )
        // The failure still carries the note: it names values not deleted.
        if removedPaths.contains(where: { files.fileExists($0) }) {
            return UninstallPerformed(text: "", emitted: false, leftovers: leftovers, ownedPathStillExists: true,
                gitHooksKept: gitHooksKept)
        }

        let report = UninstallReport(
            removedHosts: removedHosts,
            occupiedHosts: occupiedHosts,
            removedLaunchAgent: launchAgentExisted,
            removedBinaries: binariesExisted,
            removedConfigArtifacts: configExisted || purgedData,
            incomplete: leftovers.purgeFailed
        )
        let formatted = SetupFormat.uninstallStdout(
            report: report,
            appearance: appearance,
            clock: clock,
            animate: animate,
            write: write
        )
        return UninstallPerformed(
            text: formatted.text, emitted: formatted.emitted, leftovers: leftovers, ownedPathStillExists: false,
            removedHosts: removedHosts, pathLinesRemoved: pathLines.removed, pathLinesKept: pathLines.kept,
            gitHooksKept: gitHooksKept, report: report)
    }

    /// Takes rv's block out of every pre-commit hook `rv secrets hook
    /// install` recorded. A hook that is gone, or no longer has the block,
    /// is done. Returns the hooks still holding it; their entries stay.
    static func takeBackGitHooks(configDirectory: String) -> [String] {
        var kept: [String] = []
        for entry in InstallRecord.read(configDirectory: configDirectory).entries
        where entry.kind == InstallRecord.gitHookKind {
            let hook = URL(fileURLWithPath: entry.target, isDirectory: false)
            if SecretGitHook.hasBlock(hookFile: hook), case .failure = SecretGitHook.uninstall(hookFile: hook) {
                kept.append(entry.target)
            } else {
                InstallRecord.remove(target: entry.target, configDirectory: configDirectory)
            }
        }
        return kept
    }

    /// Boots out every rv job this HOME's real supervisor runs. Only the
    /// evaluate service's bootout is fatal: it is the one that must be gone
    /// before its binaries are.
    private static func stopServices(
        env: SetupEnvironment,
        custodianAgentExisted: Bool,
        judgeAgentExisted: Bool,
        auditForwardAgentExisted: Bool
    ) throws(SetupError) {
        if env.supervisor == .launchd, env.touchLaunchd {
            let uid = env.uid()
            if custodianAgentExisted {
                try? env.launchctl.bootout(
                    domain: LaunchdDomain.user(uid), label: custodianLaunchAgentLabel)
                try? env.launchctl.bootout(
                    domain: LaunchdDomain.gui(uid), label: custodianLaunchAgentLabel)
            }
            if judgeAgentExisted {
                try? env.launchctl.bootout(
                    domain: LaunchdDomain.user(uid), label: judgeLaunchAgentLabel)
                try? env.launchctl.bootout(
                    domain: LaunchdDomain.gui(uid), label: judgeLaunchAgentLabel)
            }
            if auditForwardAgentExisted {
                try? env.launchctl.bootout(
                    domain: LaunchdDomain.user(uid), label: AuditForwardInstall.label)
                try? env.launchctl.bootout(
                    domain: LaunchdDomain.gui(uid), label: AuditForwardInstall.label)
            }
            try? env.launchctl.bootout(domain: LaunchdDomain.user(uid), label: launchAgentLabel)
            do {
                try env.launchctl.bootout(domain: LaunchdDomain.gui(uid), label: launchAgentLabel)
            } catch {
                throw SetupError.launchctlApplyFailed(.bootout)
            }
        }
        if env.supervisor == .systemdUser, env.touchSystemd {
            do {
                try env.systemctl.disableNow(unit: SystemdUserTemplate.unitName)
            } catch {
                throw SetupError.systemdApplyFailed(.disable)
            }
            // An rvd setup started without a supervisor (no systemd user
            // manager); a no-op once systemd stopped its own.
            env.directRvd.stop(rvdPath: env.rvdPath)
        }
    }

    /// Judge weights survive a default uninstall (they are large and slow
    /// to fetch again); say where they are and how to drop them.
    static func keptModelsNote(layout: OwnedPaths, files: FileOps) -> String {
        guard files.fileExists(layout.modelsDirectory) else { return "" }
        return "\(CommandVocabulary.Glyph.watched.rawValue) Kept judge weights at \(layout.modelsDirectory).\n"
            + "> Delete them: rv uninstall --remove-models\n"
    }

    /// Removes a file that is rv's hook or calls it, and proves it went: one
    /// left behind calls an rv that is about to be deleted, and every tool
    /// call of that agent then fails.
    static func removeHookFile(_ path: String, of host: HookHost, files: FileOps) throws(SetupError) {
        files.removeFile(atPath: path)
        if files.fileExists(path) { throw SetupError.hostHookRemoveFailed(host, path: path) }
    }

    /// Removes rv-fingerprinted Cursor handlers only. Returns whether anything changed.
    static func removeCursorRVHooks(at path: String, files: FileOps) throws(SetupError) -> Bool {
        if files.isSymbolicLink(path) {
            return false
        }
        guard let data = files.readData(path) else { return false }
        let next: Data?
        do {
            next = try CursorHooksMerge.uninstall(existingData: data)
        } catch {
            throw SetupError.hostHookWriteFailed(.cursor)
        }
        guard let next else {
            try removeHookFile(path, of: .cursor, files: files)
            return true
        }
        if next == data {
            return false
        }
        do {
            try files.writeData(next, to: path)
        } catch {
            throw SetupError.hostHookWriteFailed(.cursor)
        }
        return true
    }

    /// Removes rv-fingerprinted Codex handlers only. Returns whether anything changed.
    static func removeCodexRVHooks(at path: String, files: FileOps) throws(SetupError) -> Bool {
        if files.isSymbolicLink(path) {
            return false
        }
        guard let data = files.readData(path) else { return false }
        let next: Data?
        do {
            next = try CodexHooksMerge.uninstall(existingData: data)
        } catch {
            throw SetupError.hostHookWriteFailed(.codex)
        }
        guard let next else {
            try removeHookFile(path, of: .codex, files: files)
            return true
        }
        if next == data {
            return false
        }
        do {
            try files.writeData(next, to: path)
        } catch {
            throw SetupError.hostHookWriteFailed(.codex)
        }
        return true
    }

    /// Strips the rv-owned `managed_hooks_path` key only when it points at our
    /// hooks file. Foreign keys, malformed bytes, and symlinks are left
    /// untouched; `settings.json` itself is never removed. Returns whether
    /// anything changed.
    static func removeMuseSettingsKey(
        at path: String,
        hooksPath: String,
        files: FileOps
    ) throws(SetupError) -> Bool {
        if files.isSymbolicLink(path) {
            return false
        }
        guard let data = files.readData(path) else { return false }
        let stripped = MuseSettingsMerge.strip(existingData: data, hooksPath: hooksPath)
        if stripped.changed == false {
            return false
        }
        do {
            try files.writeData(stripped.data, to: path)
        } catch {
            throw SetupError.hostHookWriteFailed(.muse)
        }
        return true
    }

    /// Removes rv-fingerprinted Claude handlers only. Returns whether anything changed.
    static func removeClaudeRVHooks(at path: String, files: FileOps) throws(SetupError) -> Bool {
        try applyClaudeUninstall(at: path, files: files, unreadable: .fail)
    }

    /// Occupied foreign/tampered `rv-guard.py` still strips on uninstall.
    static func stripClaudeFingerprintLeavingOccupied(
        at path: String,
        files: FileOps
    ) throws(SetupError) -> Bool {
        try applyClaudeUninstall(at: path, files: files, unreadable: .leave)
    }

    private enum ClaudeUnreadableUninstall {
        case fail
        case leave
    }

    private static func applyClaudeUninstall(
        at path: String,
        files: FileOps,
        unreadable: ClaudeUnreadableUninstall
    ) throws(SetupError) -> Bool {
        if files.isSymbolicLink(path) {
            return false
        }
        guard let data = files.readData(path) else {
            return try removeClaudeAdapterIfCurrent(settingsPath: path, files: files)
        }
        let next: Data?
        do {
            next = try ClaudeSettingsMerge.uninstall(existingData: data)
        } catch {
            switch unreadable {
            case .fail:
                throw SetupError.hostHookWriteFailed(.claude)
            case .leave:
                return false
            }
        }
        var wroteSettings = false
        if let next {
            if next != data {
                do {
                    try files.writeData(next, to: path)
                } catch {
                    throw SetupError.hostHookWriteFailed(.claude)
                }
                wroteSettings = true
            }
        } else {
            try removeHookFile(path, of: .claude, files: files)
            wroteSettings = true
        }
        let removedAdapter = try removeClaudeAdapterIfCurrent(settingsPath: path, files: files)
        return wroteSettings || removedAdapter
    }

    /// Removes rv-fingerprinted Antigravity handlers only. Returns whether anything changed.
    static func removeAntigravityRVHooks(at path: String, files: FileOps) throws(SetupError) -> Bool {
        try applyAntigravityUninstall(at: path, files: files, unreadable: .fail)
    }

    /// Occupied foreign/tampered `rv-guard.py` still strips on uninstall.
    static func stripAntigravityFingerprintLeavingOccupied(
        at path: String,
        files: FileOps
    ) throws(SetupError) -> Bool {
        try applyAntigravityUninstall(at: path, files: files, unreadable: .leave)
    }

    private enum AntigravityUnreadableUninstall {
        case fail
        case leave
    }

    private static func applyAntigravityUninstall(
        at path: String,
        files: FileOps,
        unreadable: AntigravityUnreadableUninstall
    ) throws(SetupError) -> Bool {
        if files.isSymbolicLink(path) {
            return false
        }
        guard let data = files.readData(path) else {
            return try removeAntigravityAdapterIfCurrent(hooksPath: path, files: files)
        }
        let next: Data?
        do {
            next = try AntigravityHooksMerge.uninstall(existingData: data)
        } catch {
            switch unreadable {
            case .fail:
                throw SetupError.hostHookWriteFailed(.antigravity)
            case .leave:
                return false
            }
        }
        var wroteHooks = false
        if let next {
            if next != data {
                do {
                    try files.writeData(next, to: path)
                } catch {
                    throw SetupError.hostHookWriteFailed(.antigravity)
                }
                wroteHooks = true
            }
        } else {
            try removeHookFile(path, of: .antigravity, files: files)
            wroteHooks = true
        }
        let removedAdapter = try removeAntigravityAdapterIfCurrent(hooksPath: path, files: files)
        return wroteHooks || removedAdapter
    }

    /// Removes `~/.gemini/config/hooks/rv-guard.py` when it is the current rv adapter.
    private static func removeAntigravityAdapterIfCurrent(hooksPath: String, files: FileOps) throws(SetupError) -> Bool {
        let adapterPath = AntigravityHooksMerge.adapterPath(hooksPath: hooksPath)
        if files.isSymbolicLink(adapterPath) {
            return false
        }
        guard let data = files.readData(adapterPath),
              let text = String(data: data, encoding: .utf8),
              let adapter = try? HostAdapterResources.load(for: .antigravity),
              adapter.matchesCurrent(text)
        else {
            return false
        }
        try removeHookFile(adapterPath, of: .antigravity, files: files)
        return true
    }

    /// Removes `~/.claude/hooks/rv-guard.py` when it is the current rv adapter.
    private static func removeClaudeAdapterIfCurrent(settingsPath: String, files: FileOps) throws(SetupError) -> Bool {
        let adapterPath = ClaudeSettingsMerge.adapterPath(settingsPath: settingsPath)
        if files.isSymbolicLink(adapterPath) {
            return false
        }
        guard let data = files.readData(adapterPath),
              let text = String(data: data, encoding: .utf8),
              let adapter = try? HostAdapterResources.load(for: .claude),
              adapter.matchesCurrent(text)
        else {
            return false
        }
        try removeHookFile(adapterPath, of: .claude, files: files)
        return true
    }
}
