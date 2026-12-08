import Foundation

/// Codex's ChatGPT sign-in, held by rv (pieces 3.2, 3.3). Not offered by
/// `rv login` yet: OpenAI's terms for a tool holding this login are an
/// open decision (`docs/plans/box-logins-spike.md`). The pure parts are
/// here so the decision, not the code, is what is left.
///
/// rv's session is its own: rv runs the official `codex login` with
/// `CODEX_HOME` set to an rv-owned folder, reads that folder's `auth.json`
/// once (`importSession`), moves the refresh token into its key store and
/// deletes the file. The user's `~/.codex/auth.json` is never read, so
/// neither copy rotates the other's refresh token away.
public enum CodexChatGPTLogin {
    /// `<config>/logins/codex`: the `CODEX_HOME` rv's own sign-in writes to.
    public static func signInHome(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent("logins", isDirectory: true)
            .appendingPathComponent("codex", isDirectory: true)
    }

    /// The official sign-in, run in the user's terminal with
    /// `CODEX_HOME=signInHome` so it never touches `~/.codex`.
    public static let signInArguments = ["login", "-c", "cli_auth_credentials_store=\"file\""]

    /// Refresh endpoint and Codex's public client id, used host-side only.
    /// Read from third-party clients, not OpenAI docs: verify in the spike.
    static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"

    /// What rv keeps from its own sign-in. `refreshToken` goes to the key
    /// store; the account id and plan are not secrets and shape the box's
    /// stand-in `id_token`.
    public struct Session: Sendable, Equatable {
        public let refreshToken: String
        public let accountID: String
        public let planType: String?
    }

    public enum ImportFailure: Error, Sendable, Equatable {
        case notJSON
        case notChatGPT
        case missing(String)
    }

    /// Reads rv's own `auth.json` (never the user's): `auth_mode` must be
    /// `chatgpt`, with a refresh token and an account id, from
    /// `tokens.account_id` or the id token's claims.
    public static func importSession(_ data: Data) -> Result<Session, ImportFailure> {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.notJSON)
        }
        if let mode = root["auth_mode"] as? String, mode.lowercased() != "chatgpt" { return .failure(.notChatGPT) }
        guard let tokens = root["tokens"] as? [String: Any] else { return .failure(.missing("tokens")) }
        guard let refresh = tokens["refresh_token"] as? String, OAuthTokenMinter.usableToken(refresh) else {
            return .failure(.missing("tokens.refresh_token"))
        }
        let claims = (tokens["id_token"] as? String).flatMap(jwtClaims)
        let auth = claims?["https://api.openai.com/auth"] as? [String: Any]
        guard let account = (tokens["account_id"] as? String) ?? (auth?["chatgpt_account_id"] as? String),
            safeClaim(account)
        else { return .failure(.missing("account id")) }
        let plan = (auth?["chatgpt_plan_type"] as? String).flatMap { safeClaim($0) ? $0 : nil }
        return .success(Session(refreshToken: refresh, accountID: account, planType: plan))
    }

    /// The `oauth` source the gateway refreshes from, host-side. Nil only
    /// if the constant token URL failed to parse, which it never does.
    public static func source(refreshToken item: SecretKeychainItem) -> OAuthSource? {
        tokenURL.map { OAuthSource(tokenURL: $0, clientID: clientID, refreshToken: item, scope: "openid profile email") }
    }

    /// The box's `~/.codex/auth.json`: both tokens are placeholders, the
    /// id token is unsigned and carries only the account id and plan, and
    /// `last_refresh` is launch time so Codex does not try to refresh for
    /// days. A refresh it tries anyway sends only a placeholder.
    public static func boxAuthFile(
        accessPlaceholder: String, refreshPlaceholder: String, session: Session, now: Date
    ) -> Data? {
        var auth: [String: Any] = ["chatgpt_account_id": session.accountID]
        if let plan = session.planType { auth["chatgpt_plan_type"] = plan }
        guard let idToken = unsignedJWT(claims: ["https://api.openai.com/auth": auth]) else { return nil }
        let formatter = ISO8601DateFormatter()
        let object: [String: Any] = [
            "auth_mode": "chatgpt",
            "OPENAI_API_KEY": NSNull(),
            "last_refresh": formatter.string(from: now),
            "tokens": [
                "access_token": accessPlaceholder,
                "refresh_token": refreshPlaceholder,
                "id_token": idToken,
                "account_id": session.accountID,
            ],
        ]
        return try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    /// The box's model provider for a ChatGPT login: Codex sends the
    /// sign-in's bearer token and account id to rv's gateway.
    public static func boxConfig(user: String, baseURL: String) -> String {
        CodexConfigFile.routed(user, baseURL: baseURL, keyVariable: "OPENAI_API_KEY")
            .replacingOccurrences(
                of: "env_key = \"OPENAI_API_KEY\"\n", with: "requires_openai_auth = true\n")
    }

    // MARK: JWT, claims only

    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = base64URLDecoded(String(parts[1])) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `alg: none`, empty signature: it proves nothing and is worth nothing.
    static func unsignedJWT(claims: [String: Any]) -> String? {
        guard let header = try? JSONSerialization.data(withJSONObject: ["alg": "none", "typ": "JWT"], options: .sortedKeys),
            let body = try? JSONSerialization.data(withJSONObject: claims, options: .sortedKeys)
        else { return nil }
        return base64URL(header) + "." + base64URL(body) + "."
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecoded(_ text: String) -> Data? {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        return Data(base64Encoded: base)
    }

    /// Ids and plan names: short, letters, digits, `-` and `_` only.
    static func safeClaim(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count)
            && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }
    }
}
