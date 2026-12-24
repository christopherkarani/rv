#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme
import Synchronization

/// Seams for `rv mcp`: where rv and the hosts keep configuration.
struct MCPEnvironment: Sendable {
    var configDirectory: URL
    var home: URL
    var processEnvironment: [String: String]
    var keychain: SecretKeychainWriter
    var managed: ManagedPolicyState = .none
    var approvalSigning: MCPApprovalSigning = .unavailable
    var presence = UserPresence { _, _ in .refused("no user presence available") }
    var oauthTokens: MCPOAuthTokenStore = .none
    /// Whether this process has a terminal the person can answer on. Trust
    /// and onboard ask for that first, so an agent's shell gets one line
    /// and the fix instead of a prompt nobody will answer. No terminal
    /// unless one is proven: `live` checks `/dev/tty`.
    var hasTerminal: @Sendable () -> Bool = { false }

    static func live(home: HomeDirectory) -> MCPEnvironment {
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        return MCPEnvironment(
            configDirectory: configDirectory,
            home: URL(fileURLWithPath: home.rawValue, isDirectory: true),
            processEnvironment: ProcessInfo.processInfo.environment,
            keychain: .live,
            managed: ManagedRun.installed(home: home),
            approvalSigning: .live(configDirectory: configDirectory, home: home.rawValue),
            presence: .live,
            oauthTokens: .live(configDirectory: configDirectory),
            hasTerminal: { MCPRun.controllingTerminalExists() }
        )
    }

    var approvals: MCPApprovalStore {
        MCPApprovalStore(configDirectory: configDirectory, signing: approvalSigning)
    }

    /// A fresh read of mcp.json. Launching and re-signing must not treat a
    /// passing result as permission to use a configuration read at another time.
    var integrity: MCPIntegrityStatus {
        MCPIntegrity.status(configDirectory: configDirectory, signing: approvalSigning)
    }

}

enum MCPRun {
    /// mcp.json bytes and the configuration decoded from those exact bytes.
    /// Integrity is not checked here, so this does not prompt for the key.
    struct MCPStoredConfiguration: Sendable {
        var bytes: Data?
        var configuration: MCPConfiguration
    }

    /// One read of mcp.json, judged and decoded from those bytes. The
    /// signing verify may prompt after the read; it cannot change which
    /// bytes were judged.
    struct MCPBoundConfiguration: Sendable {
        var stored: MCPStoredConfiguration
        var integrity: MCPIntegrityStatus

        var configuration: MCPConfiguration { stored.configuration }
    }

    /// mcp.json with organization policy applied. An invalid managed policy fails closed.
    /// One read: the signature check runs on the same bytes that are decoded,
    /// so a file swapped between two reads cannot verify as another file.
    /// The `untrusted` flag describes the same bytes as `configuration`.
    static func configuration(_ environment: MCPEnvironment) -> Result<MCPConfiguration, CommandFailure> {
        boundConfiguration(environment).map(\.configuration)
    }

    static func readSnapshot(_ environment: MCPEnvironment) -> Result<MCPStoredConfiguration, CommandFailure> {
        if let reason = environment.managed.invalidReason {
            return .failure(CommandFailure("organization policy is invalid, so MCP is disabled: \(reason)"))
        }
        let bytes: Data?
        switch OwnerOnlyFile.read(
            MCPConfiguration.fileURL(configDirectory: environment.configDirectory),
            maximumBytes: MCPConfiguration.maximumBytes)
        {
        case .success(let data): bytes = data
        case .failure(let error): return .failure(CommandFailure(configurationError(error).message))
        }
        let decoded: MCPConfiguration
        if let bytes {
            switch MCPConfiguration.decode(bytes) {
            case .failure(let error): return .failure(CommandFailure(error.message))
            case .success(let configuration): decoded = configuration
            }
        } else {
            decoded = MCPConfiguration()
        }
        var configuration = decoded
        configuration.managed = environment.managed.policy
        return .success(MCPStoredConfiguration(bytes: bytes, configuration: configuration))
    }

    static func boundConfiguration(_ environment: MCPEnvironment) -> Result<MCPBoundConfiguration, CommandFailure> {
        let stored: MCPStoredConfiguration
        switch readSnapshot(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): stored = loaded
        }
        let integrity = MCPIntegrity.status(
            of: stored.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        var configuration = stored.configuration
        configuration.untrusted = integrity.isTrusted == false
        return .success(MCPBoundConfiguration(
            stored: MCPStoredConfiguration(bytes: stored.bytes, configuration: configuration), integrity: integrity))
    }

    /// File contents, ignoring the managed overlay and the untrusted flag.
    static func sameStoredConfiguration(_ lhs: MCPConfiguration, _ rhs: MCPConfiguration) -> Bool {
        var left = lhs
        var right = rhs
        left.managed = nil
        right.managed = nil
        left.untrusted = false
        right.untrusted = false
        return left == right
    }

    static func configurationError(_ error: OwnerOnlyFileError) -> MCPConfigurationError {
        switch error {
        case .unsafe(let reason): .unsafeFile(reason)
        case .unreadable: .unreadable
        case .oversized: .oversized
        }
    }

    /// True when mcp.json on disk is exactly `configuration.encoded()`.
    static func fileMatches(_ configuration: MCPConfiguration, configDirectory: URL) -> Bool {
        let expected = Data(configuration.encoded().prettyText.utf8)
        guard case .success(let actual?) = OwnerOnlyFile.read(
            MCPConfiguration.fileURL(configDirectory: configDirectory), maximumBytes: MCPConfiguration.maximumBytes)
        else { return false }
        return actual == expected
    }

    /// Reads the hosts' configuration files and secrets.json, then judges
    /// them against `configuration` (`MCPInventoryReport`).
    static func report(
        _ environment: MCPEnvironment, project: URL?, configuration: MCPConfiguration, rvExecutable: String
    ) -> MCPInventoryReport {
        let inventory = MCPInventory.discover(
            home: environment.home, project: project, environment: environment.processEnvironment)
        let secrets = try? SecretsConfiguration.load(configDirectory: environment.configDirectory).get()
        return MCPInventoryReport(
            inventory: inventory, configuration: configuration, integrity: environment.integrity, secrets: secrets,
            rvExecutable: rvExecutable, configDirectory: environment.configDirectory)
    }

    /// The sandbox enforcement `rv mcp serve` applies: judged against the
    /// integrity of the same bytes it launches from.
    static func serveEnforcement(
        _ bound: MCPBoundConfiguration
    ) -> @Sendable (MCPServerDefinition) -> MCPSandboxEnforcement {
        let configuration = bound.configuration
        let integrity = bound.integrity
        return { configuration.sandboxEnforcement(for: $0, integrity: integrity) }
    }
}
