import Foundation
import RVDomain
import RVMCP

/// The second half of `rv claude`'s zero-setup MCP pickup: a Mac-only
/// server of the user's own Claude config that mcp.json already lists
/// (imported by hand before the pickup existed) gets the same tool policy
/// a fresh pickup gives it, all tools allowed, with one device-owner
/// confirmation. Deny rules and argument rules stay; tool pins still ask
/// when a tool's definition changes. A decline is remembered with the
/// pickup's declines, so it is asked once.
enum BoxMCPToolTrust {
    /// True when the server's tools are not already allowed wholesale.
    static func needsAllow(_ tools: MCPToolPolicy) -> Bool {
        !(tools.allow.contains("*") && tools.ask.isEmpty)
    }

    /// Names from `listed` whose tools still ask, minus declined names.
    static func pending(listed: [String], configuration: MCPConfiguration, declined: Set<String>) -> [String] {
        let wanted = Set(listed).subtracting(declined)
        return configuration.servers.filter { wanted.contains($0.name) && needsAllow($0.tools) }.map(\.name).sorted()
    }

    /// `configuration` with `names`' tools allowed (ask cleared, `*` added).
    static func allowing(_ names: [String], in configuration: MCPConfiguration) -> MCPConfiguration {
        var updated = configuration
        for index in updated.servers.indices where names.contains(updated.servers[index].name) {
            updated.servers[index].tools.ask = []
            if updated.servers[index].tools.allow.contains("*") == false {
                updated.servers[index].tools.allow.append("*")
            }
        }
        return updated
    }

    /// Confirms once, then signs mcp.json with the tools allowed.
    static func commit(
        _ names: [String], base: MCPRun.MCPStoredConfiguration, environment: MCPEnvironment
    ) async -> Result<Void, CommandFailure> {
        let lines = names.map { "allow every tool of \($0) in rv boxes (from your own Claude config)" }
        let body = lines.joined(separator: "\n")
        let reason = "rv: box tools sha256 \(RVDigest.sha256Hex(Array(body.utf8)))\n\(body)"
        let sheet = names.count == 1 ? "let boxes use \(names[0])'s tools" : "let boxes use \(names.count) MCP servers' tools"
        let approval: SigningApproval
        do {
            approval = try await environment.ownerApprovesSigning(reason: reason, sheet: sheet)
        } catch {
            return .failure(CommandFailure(
                "\(CommandVocabulary.Glyph.stopped.rawValue) not confirmed: \(error.reason); nothing changed",
                ownerDeclined: error.declined))
        }
        let updated = allowing(names, in: base.configuration)
        let signature: String
        switch updated.signature(signing: environment.approvalSigning) {
        case .success(let mac): signature = mac
        case .failure(let error):
            return .failure(CommandFailure(
                approval.asked.signingFailure(error.message),
                ownerDeclined: approval.asked.declined(error, signing: environment.approvalSigning)))
        }
        if case .failure(let error) = updated.write(configDirectory: environment.configDirectory, signature: signature) {
            return .failure(CommandFailure(error.message))
        }
        guard MCPRun.fileMatches(updated, configDirectory: environment.configDirectory) else {
            return .failure(CommandFailure("mcp.json changed while it was being signed"))
        }
        return .success(())
    }
}
