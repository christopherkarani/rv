import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy

extension MCPAdoptRun {
    /// `rv mcp remove [<host>] [--forget]`: put back every host entry rv
    /// pointed at its gateway that is still as rv wrote it. With
    /// `--forget`, also take out of mcp.json the servers no host still
    /// runs through rv, and delete the keys only they read. Owner-only,
    /// like add, and one confirmation covers all of it.
    static func remove(
        hosts: Set<MCPHost>?, typed: String?, project: URL? = nil, forget: Bool = false, preview: Bool,
        environment: MCPEnvironment,
        show: @escaping @Sendable (String) -> Void
    ) async -> Result<String, CommandFailure> {
        let words = MCPAdoptText.words("remove", typed: typed) + (forget ? " --forget" : "")
        let again = "\(CommandVocabulary.Command.mcp.invocation) " + words
        if preview == false, environment.hasTerminal() == false {
            return .failure(MCPRun.needsTerminal(words, "nothing changed"))
        }
        let records = MCPAdoption.setupRecords(configDirectory: environment.configDirectory)
        let selected = hosts.map { set in MCPHost.allCases.filter(set.contains) }
        let scopes: [MCPHost?] = selected.map { $0.map(Optional.some) } ?? [nil]
        let changes = scopes.flatMap { MCPAdoption.undoPreview(records: records, host: $0) }
        let relaid = Set(changes.map(\.path)).filter { MCPAdoption.isRelaid(URL(fileURLWithPath: $0)) }
        let state = forgetState(changes: changes, hosts: hosts, project: project, environment: environment)
        if forget, case .failure(let failure) = state { return .failure(failure) }
        let plan = (try? state.get())?.plan ?? MCPForgetPlan()
        var lines = changes.isEmpty && forget
            ? [] : MCPAdoptText.removal(changes, relaid: relaid, hosts: selected ?? [], home: environment.home)
        if forget { lines += MCPAdoptText.forgetting(plan) }
        guard changes.isEmpty == false || (forget && plan.isEmpty == false) else {
            if forget, lines.isEmpty { lines = ["\(CommandVocabulary.Glyph.rv.rawValue) rv has nothing to put back or forget"] }
            return .success(lines.joined(separator: "\n") + "\n")
        }
        if preview {
            lines += ["  nothing changed yet", "\(CommandVocabulary.Glyph.next.rawValue) \(again)"]
            return .success(lines.joined(separator: "\n") + "\n")
        }
        show(lines.joined(separator: "\n") + "\n")
        if case .failure(let failure) = await confirm("remove", lines, environment: environment) {
            return .failure(failure)
        }
        var result = Applied()
        for host in scopes where changes.isEmpty == false {
            switch MCPHostSetup.undo(host: host, servers: nil, configDirectory: environment.configDirectory) {
            case .success(let undone):
                result.changed += undone.changed
                result.skipped += undone.skipped
            case .failure(let error):
                var text = stopped(error, applied: result, undo: again)
                if forget { text += "\n  nothing was forgotten" }
                return .failure(CommandFailure(text))
            }
        }
        let changed = MCPHost.allCases.filter { host in changes.contains { $0.host == host } }
        var done = changes.isEmpty ? [] : MCPAdoptText.removed(changed: result.changed, skipped: result.skipped, hosts: changed)
        guard forget, case .success(let loaded) = state else {
            // Not asked to forget: say what stays, and the one command that forgets it.
            if plan.isEmpty == false {
                done = done.filter { $0.hasPrefix("  rv's mcp.json") == false }
                done.append("  " + plan.servers.map(MCPDisplayedText.field).joined(separator: ", ")
                    + " stay\(plan.servers.count == 1 ? "s" : "") in rv's mcp.json with \(plan.servers.count == 1 ? "its" : "their") keys")
                done.append("\(CommandVocabulary.Glyph.next.rawValue) \(again) --forget")
            }
            return .success(done.joined(separator: "\n") + "\n")
        }
        done = done.filter { $0.hasPrefix("  rv's mcp.json") == false }
        // Re-plan from what is on disk now: undo may have left an entry
        // that changed during the prompt, and mcp.json or secrets.json may
        // have changed. Forget no more than the owner confirmed.
        let now: ForgetState
        switch forgetState(changes: [], hosts: hosts, project: project, environment: environment) {
        case .failure(let failure):
            return .failure(CommandFailure((done + [failure.message.components(separatedBy: "\n")[0]
                + "; nothing was forgotten"]).joined(separator: "\n")))
        case .success(let fresh): now = fresh
        }
        if now.base.bytes != loaded.base.bytes || now.secrets != loaded.secrets {
            let file = now.base.bytes != loaded.base.bytes ? MCPConfiguration.fileName : SecretsConfiguration.fileName
            return .failure(CommandFailure((done + [
                "\(CommandVocabulary.Glyph.stopped.rawValue) \(file) changed since you confirmed; nothing forgotten",
                "\(CommandVocabulary.Glyph.next.rawValue) \(again)",
            ]).joined(separator: "\n")))
        }
        var final = now
        final.plan = now.plan.narrowed(to: plan)
        let outcome = commitForget(final, environment: environment)
        if outcome.serversForgotten {
            var adopted = MCPAdoptedServers.load(configDirectory: environment.configDirectory)
            for name in final.plan.servers { adopted[name] = nil }
            MCPAdoptedServers.save(adopted, configDirectory: environment.configDirectory)
        }
        let report = done + MCPAdoptText.forgot(outcome, plan: final.plan)
        return outcome.failed ? .failure(CommandFailure(report.joined(separator: "\n"))) : .success(report.joined(separator: "\n") + "\n")
    }

    /// What forgetting reads first: mcp.json as signed, secrets.json, and
    /// the plan made from them and the host entries before the put-back.
    struct ForgetState: Sendable {
        var base: MCPRun.MCPStoredConfiguration
        var secrets: SecretsConfiguration
        var plan: MCPForgetPlan
    }

    static func forgetState(
        changes: [MCPRouteChange], hosts: Set<MCPHost>?, project: URL?, environment: MCPEnvironment
    ) -> Result<ForgetState, CommandFailure> {
        let base: MCPRun.MCPStoredConfiguration
        switch MCPRun.readSnapshot(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): base = loaded
        }
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(CommandFailure("\(CommandVocabulary.Glyph.stopped.rawValue) \(error.message); nothing changed"))
        case .success(let loaded): secrets = loaded
        }
        // Every place a server may still be routed: the host entries (the
        // project's too, as add reads them) and every manifest entry still
        // as rv wrote it, wherever its file is.
        let inventory = MCPInventory.discover(home: environment.home, project: project, environment: environment.processEnvironment)
        let stillRouted = MCPAdoption.undoPreview(
            records: MCPAdoption.setupRecords(configDirectory: environment.configDirectory), host: nil)
        let plan = MCPAdoption.forgetPlan(
            adopted: MCPAdoptedServers.load(configDirectory: environment.configDirectory), hosts: hosts,
            removing: changes, stillRouted: stillRouted, entries: inventory.entries,
            configuration: base.configuration, secrets: secrets)
        if plan.isEmpty == false {
            let integrity = MCPIntegrity.status(
                of: base.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
            if let problem = integrity.problem {
                return .failure(CommandFailure(
                    "\(CommandVocabulary.Glyph.stopped.rawValue) \(problem); nothing changed\n"
                        + "\(CommandVocabulary.Glyph.next.rawValue) \(CommandVocabulary.Command.mcp.invocation) trust"))
            }
        }
        return .success(ForgetState(base: base, secrets: secrets, plan: plan))
    }

    /// What forgetting did, step by step, so a stop part way is told exactly.
    struct ForgetOutcome: Sendable, Equatable {
        /// mcp.json no longer has the servers.
        var serversForgotten = false
        /// secrets.json no longer defines the deleted keys.
        var keysUndefined = false
        /// Keychain items deleted, and those that could not be.
        var deleted: [String] = []
        var notDeleted: [String] = []
        var error: String?

        var failed: Bool { error != nil || notDeleted.isEmpty == false }
    }

    /// Signs mcp.json without the servers, then deletes each Keychain
    /// item, then drops the deleted keys from secrets.json. Nothing after
    /// a failed mcp.json write runs.
    static func commitForget(_ state: ForgetState, environment: MCPEnvironment) -> ForgetOutcome {
        var outcome = ForgetOutcome()
        guard state.plan.isEmpty == false else { return outcome }
        let updated = MCPAdoption.forgetting(state.plan, in: state.base.configuration)
        environment.approvalSigning.beginFreshAuth()
        if case .failure(let error) = updated.write(configDirectory: environment.configDirectory, signing: environment.approvalSigning) {
            outcome.error = "mcp.json: \(error.message)"
            return outcome
        }
        outcome.serversForgotten = true
        guard state.plan.keys.isEmpty == false else { return outcome }
        for key in state.plan.keys {
            if environment.keychain.delete(SecretKeychain.service, key) {
                outcome.deleted.append(key)
            } else {
                outcome.notDeleted.append(key)
            }
        }
        // A key whose item could not be deleted keeps its definition, so
        // `rv secrets remove` can still find and delete it.
        guard outcome.deleted.isEmpty == false else { return outcome }
        var secrets = state.secrets
        let deleted = Set(outcome.deleted)
        secrets.secrets.removeAll { deleted.contains($0.name) }
        if case .failure(let error) = secrets.write(configDirectory: environment.configDirectory) {
            outcome.error = "\(SecretsConfiguration.fileName): \(error.message)"
            return outcome
        }
        outcome.keysUndefined = true
        return outcome
    }
}
