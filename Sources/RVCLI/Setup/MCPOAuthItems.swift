import RVMCP
import RVSecrets

/// The key store that holds `rv mcp connect`'s tokens, and how rv knows
/// which items in it are its own: a file in `mcp-oauth/` names each server.
enum MCPOAuthItems: Equatable {
    /// macOS. Every save holds the server's lock file, `.<server>.lock`.
    case keychain
    /// Linux. `.<server>.keyring` is made before tokens first go there; the
    /// other servers' tokens are files in the same folder.
    case keyring

    var nameSuffix: String {
        switch self {
        case .keychain: ".lock"
        case .keyring: MCPOAuthTokenStore.keyringMarkerSuffix
        }
    }

    var storeName: String {
        switch self {
        case .keychain: "the Keychain"
        case .keyring: "the Secret Service keyring"
        }
    }

    /// Deletes one server's item. `account` is one shell word.
    func removalCommand(account: String) -> String {
        let service = MCPOAuthTokenStore.keychainService
        return switch self {
        case .keychain: "security delete-generic-password -s \(service) -a \(account)"
        case .keyring: "secret-tool clear service \(service) account \(account)"
        }
    }
}
