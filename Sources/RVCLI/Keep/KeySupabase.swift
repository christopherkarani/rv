import Foundation

/// Supabase's two sorts of key. The account's token goes to Supabase's own
/// API; a project's keys go to that project's address, which the older ones
/// carry inside them.
enum KeySupabase {
    /// What a project's older key, a signed token, says of itself.
    struct Token: Decodable, Equatable {
        var iss: String
        /// `abcdefghijklmnopqrst`, of `https://<ref>.supabase.co`.
        var ref: String
        /// `service_role` or `anon`.
        var role: String

        var kind: String { role == "anon" ? "public key" : "project key" }
        var name: String { role == "anon" ? "SUPABASE_ANON_KEY" : "SUPABASE_SERVICE_ROLE_KEY" }
        var site: String { "\(ref).supabase.co" }
    }

    /// Names whose key goes to a project, not to Supabase's own API.
    static let projectNames: Set<String> = [
        "SUPABASE_SERVICE_ROLE_KEY", "SUPABASE_SECRET_KEY", "SUPABASE_ANON_KEY", "SUPABASE_PUBLISHABLE_KEY",
    ]

    /// Read, never trusted: it only fills in the address rv would ask for.
    static func token(_ value: String) -> Token? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard value.hasPrefix("eyJ"), parts.count == 3, value.utf8.count <= 4_096 else { return nil }
        var body = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        body += String(repeating: "=", count: (4 - body.count % 4) % 4)
        guard let data = Data(base64Encoded: body) else { return nil }
        let token: Token
        do { token = try JSONDecoder().decode(Token.self, from: data) } catch { return nil }
        guard token.iss == "supabase", ["anon", "service_role"].contains(token.role), (8...40).contains(token.ref.count),
            token.ref.utf8.allSatisfy(KeyFingerprint.alnum)
        else { return nil }
        return token
    }

    /// The name this key goes by in a project's own files.
    static func name(_ value: String) -> String? {
        if value.hasPrefix("sb_secret_") { return "SUPABASE_SECRET_KEY" }
        if value.hasPrefix("sb_publishable_") { return "SUPABASE_PUBLISHABLE_KEY" }
        if value.hasPrefix("sbp_") { return "SUPABASE_ACCESS_TOKEN" }
        return token(value)?.name
    }
}
