
/// A Keychain item that rv itself writes and reads. The set is closed: each
/// case fixes one rv-owned service (its payload only picks the account under
/// it), so `OwnedKeychain` cannot be pointed at a service rv does not own and
/// become a read path around organization policy. User secret definitions
/// are never owned items.
public enum OwnedKeychainItem: Sendable {
    /// The tokens `rv mcp connect` stores for one MCP server (service
    /// `mcpOAuthService`, account = server name).
    case mcpOAuthTokens(server: String)

    /// Keychain service of the MCP OAuth token store.
    public static let mcpOAuthService = "rv.mcp.oauth"

    var service: String {
        switch self {
        case .mcpOAuthTokens: Self.mcpOAuthService
        }
    }

    var account: String {
        switch self {
        case .mcpOAuthTokens(let server): server
        }
    }
}

/// Reads the rv-owned Keychain items named by `OwnedKeychainItem`, such as
/// the MCP OAuth token store. Not for user secret definitions: those are
/// read only through `SecretRelease`, which admits them against
/// organization policy first. No organization source rule applies to an
/// owned item.
public enum OwnedKeychain {
    /// The item's value, read exactly as `SecretResolver.live` reads a
    /// `.keychain` source: trailing newlines trimmed, nil when the item is
    /// missing, empty, larger than `SecretValue.maximumBytes`, or contains
    /// NUL. On Linux this is the Secret Service item, as there.
    public static func read(_ item: OwnedKeychainItem) -> SecretValue? {
        guard let data = KeychainReader.live.read(item.service, item.account) else { return nil }
        return try? SecretResolver.value(Array(data), from: "").get()
    }
}
