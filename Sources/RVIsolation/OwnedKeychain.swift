/// Reads Keychain items that rv itself writes and reads, such as the MCP
/// OAuth token store. Not for user secret definitions: those are read only
/// through `SecretRelease`, which admits them against organization policy
/// first. No organization source rule applies to an owned item.
public enum OwnedKeychain {
    /// The item's value, read exactly as `SecretResolver.live` reads a
    /// `.keychain` source: trailing newlines trimmed, nil when the item is
    /// missing, empty, larger than `SecretValue.maximumBytes`, or contains
    /// NUL. On Linux this is the Secret Service item, as there.
    public static func read(service: String, account: String) -> SecretValue? {
        guard let data = KeychainReader.live.read(service, account) else { return nil }
        return try? SecretResolver.value(Array(data), from: "").get()
    }
}
