import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets

extension MCPRun {
    /// The write half of `rv mcp import`, shared with `rv mcp add`: check
    /// mcp.json's integrity and the organization's secret rules, show the
    /// review, ask the device owner once, then store each credential in
    /// the Keychain (by name in secrets.json) and sign mcp.json with the
    /// new servers. Any failure after a write rolls back what it stored.
    /// `routes` are host config rewrites the same confirmation covers;
    /// `stillConfirmed` runs once the owner said yes, before any write, and
    /// stops the import when what they confirmed no longer holds.
    static func commitImport(
        _ plan: MCPImportPlan, base: MCPStoredConfiguration, secrets: SecretsConfiguration,
        environment: MCPEnvironment, toolModeForFreshConfig: MCPToolMode?, routes: [String] = [],
        stillConfirmed: () -> CommandFailure? = { nil },
        keepReview: (@Sendable (String) -> Void)? = nil,
        show: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, CommandFailure> {
        let configuration = base.configuration
        let integrity = MCPIntegrity.status(
            of: base.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        if let problem = integrity.problem {
            return .failure(CommandFailure("\(problem); nothing imported"))
        }
        if let definition = plan.secrets.first?.definition,
            let reason = SecretOrganizationRules.violation(definition, policy: environment.managed.policy)
        {
            return .failure(CommandFailure("organization policy: \(reason); nothing imported"))
        }

        for secret in plan.secrets where SecretValue(secret.value) == nil {
            return .failure(CommandFailure(
                "\(secret.definition.name) is empty, contains NUL, or is over \(SecretValue.maximumBytes) bytes; nothing imported"))
        }
        let review = MCPReview.importPresenceReview(servers: plan.servers, routes: routes)
        guard MCPReview.reviewShowsEveryLiteral(plan, review.shown) else {
            return .failure(CommandFailure("import review omitted a literal value; nothing imported"))
        }
        // `rv mcp add` keeps the whole review (it is in --details, and saved
        // once confirmed) instead of printing it; the owner confirms its digest.
        if let keepReview { keepReview(review.shown) } else { show(review.shown) }
        let count = plan.servers.count
        let approval: SigningApproval
        do {
            approval = try await environment.ownerApprovesSigning(
                reason: review.reason, sheet: "add \(count) MCP server\(count == 1 ? "" : "s") to rv")
        } catch {
            return .failure(CommandFailure("not imported: \(error.reason); nothing imported", ownerDeclined: error.declined))
        }
        if let failure = stillConfirmed() { return .failure(failure) }
        var updated = configuration
        updated.servers += plan.servers
        // A first import chooses the compact tool listing: clients see only
        // rv_search_tools and rv_call_tool instead of every upstream schema.
        // Existing configs keep whatever mode the operator already chose.
        if let toolModeForFreshConfig, configuration.servers.isEmpty {
            updated.toolMode = toolModeForFreshConfig
        }
        // Signed first: the key's sheet (on macOS the only one) is answered
        // before any secret is stored, so a killed or cancelled import
        // leaves nothing behind.
        let signature: String
        switch updated.signature(signing: environment.approvalSigning) {
        case .success(let mac): signature = mac
        case .failure(let error):
            return .failure(CommandFailure(
                "not imported: \(approval.asked.signingFailure(error.message)); nothing imported",
                ownerDeclined: approval.asked.declined(error, signing: environment.approvalSigning)))
        }
        var stored: [String] = []
        func rollback() -> Bool {
            stored.allSatisfy { environment.keychain.delete(SecretKeychain.service, $0) }
        }
        // The key keeps only its newest signature for mcp.json, so the one
        // just made for `updated` left the file on disk unsigned. Any stop
        // from here signs that file again, and only while it is still the
        // file that was checked above; else the person is told to trust it.
        func failed(_ message: String) -> Result<Void, CommandFailure> {
            .failure(CommandFailure(restoreBaseSignature() ? message : "\(message); mcp.json needs `rv mcp trust`"))
        }
        func restoreBaseSignature() -> Bool {
            guard let bytes = base.bytes else { return true }
            guard case .success(let onDisk?) = OwnerOnlyFile.read(
                MCPConfiguration.fileURL(configDirectory: environment.configDirectory),
                maximumBytes: MCPConfiguration.maximumBytes), onDisk == bytes
            else { return false }
            return MCPIntegrity.sign(bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        }
        func keychainFailure(_ name: String) -> String {
            let cleared = rollback()
            let tail = cleared
                ? "nothing imported"
                : "could not remove secrets this import already stored in \(SecretKeychain.storeName)"
            return "could not store \(name) \(SecretKeychainWriter.storeFailureSuffix); \(tail)"
        }
        for secret in plan.secrets {
            guard environment.keychain.store(SecretKeychain.service, secret.definition.name, Data(secret.value.utf8)) else {
                return failed(keychainFailure(secret.definition.name))
            }
            stored.append(secret.definition.name)
        }
        if plan.secrets.isEmpty == false {
            var updatedSecrets = secrets
            updatedSecrets.secrets += plan.secrets.map(\.definition)
            if case .failure(let error) = updatedSecrets.write(configDirectory: environment.configDirectory, by: .owner(approval.owner)) {
                let cleared = rollback()
                let message = cleared ? error.message : "\(error.message); could not remove secrets this import already stored in \(SecretKeychain.storeName)"
                return failed(message)
            }
        }
        if case .failure(let error) = updated.write(configDirectory: environment.configDirectory, signature: signature) {
            let restoredSecrets: Bool
            if plan.secrets.isEmpty {
                restoredSecrets = true
            } else if case .success = secrets.write(
                configDirectory: environment.configDirectory, by: .tightening("import taken back"))
            {
                restoredSecrets = true
            } else {
                restoredSecrets = false
            }
            let cleared = rollback()
            let message = restoredSecrets && cleared
                ? error.message
                : "\(error.message); could not remove secrets this import already stored"
            return failed(message)
        }
        guard fileMatches(updated, configDirectory: environment.configDirectory) else {
            return .failure(CommandFailure("mcp.json changed while it was being signed"))
        }
        return .success(())
    }
}
