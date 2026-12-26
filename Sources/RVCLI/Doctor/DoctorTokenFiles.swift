import Foundation
import RVDomain
import RVMCP
import RVPresentation
import RVSecrets

/// Linux: MCP servers whose sign-in sits in a file, because no keyring took
/// it (`MCPOAuthKeyringStore`).
extension DoctorMoreFacts {
    struct TokenFiles: Equatable {
        /// Server names, sorted. Never empty.
        var servers: [String]
        /// What would put them in the keyring.
        var advice: String
    }
}

extension DoctorMoreProbes {
    static func tokenFiles(
        configDirectory: URL, availability: () -> SecretServiceTool.Availability = { SecretServiceTool.availability() }
    ) -> DoctorMoreFacts.TokenFiles? {
        let servers = MCPOAuthTokenStore.serversInFiles(configDirectory: configDirectory)
        guard servers.isEmpty == false else { return nil }
        return DoctorMoreFacts.TokenFiles(
            servers: servers,
            advice: MCPOAuthTokenStore.keyringAdvice(availability()) ?? MCPOAuthTokenStore.closedKeyringAdvice)
    }
}

extension DoctorMoreChecks {
    static func tokenFiles(_ facts: DoctorMoreFacts.TokenFiles) -> DoctorMoreCheck {
        let names = facts.servers.map { DisplayedText.field($0) }.joined(separator: ", ")
        let one = facts.servers.count == 1
        return DoctorMoreCheck(
            id: "mcp-token-files", row: .agents, severity: .warn,
            what: one ? "An MCP server's sign-in is in a plain file" : "MCP servers' sign-ins are in plain files",
            body: ["Any program you run can read \(one ? "it" : "them"): \(names).",
                   facts.advice.prefix(1).uppercased() + facts.advice.dropFirst() + "."],
            detail: "~/.config/rv/\(MCPOAuthTokenStore.directoryName): \(names)",
            rowNote: one ? "a sign-in in a file" : "sign-ins in files", tier: .info)
    }
}
