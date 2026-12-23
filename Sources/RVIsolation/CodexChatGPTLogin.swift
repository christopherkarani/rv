#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Codex's ChatGPT sign-in, held by rv (pieces 3.2, 3.3). Offered by
/// `rv auth codex login` (Chris approved it after the lawyer's read of
/// OpenAI's terms; `docs/plans/box-logins-spike.md`).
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

    /// `signInArguments`, with Codex's device-code flow (`--device-auth`,
    /// Codex 0.44+) when no browser on this machine can take the callback:
    /// over ssh, or when asked.
    public static func signInArguments(deviceCode: Bool) -> [String] {
        deviceCode ? ["login", "--device-auth", "-c", "cli_auth_credentials_store=\"file\""] : signInArguments
    }

    /// Whether the sign-in should use the device code: asked for, or this
    /// terminal is an ssh session (the browser callback lands on the far Mac).
    public static func wantsDeviceCode(asked: Bool, environment: [String: String]) -> Bool {
        asked || ["SSH_CONNECTION", "SSH_TTY"].contains { (environment[$0] ?? "").isEmpty == false }
    }

    /// The secret the box's access-token placeholder stands for. Its source
    /// is the `oauth` refresh grant on `refreshItem`, so the gateway mints
    /// the access token host-side and rv is the only refresher.
    public static let secretName = "RV_CODEX_ACCESS_TOKEN"
    public static let baseURLEnv = "RV_CODEX_BASE_URL"
    /// Where rv keeps the ChatGPT refresh token. A rotated one is written
    /// back here by `OAuthTokenMinter` before the new access token is used.
    public static let refreshItem = SecretKeychainItem(service: SecretKeychain.service, account: "RV_CODEX_REFRESH_TOKEN")
    /// Codex's model calls with a ChatGPT login.
    static let upstream = URL(string: "https://chatgpt.com/backend-api/codex")
    /// The responses and models calls Codex makes on that base, nothing else.
    public static let allow: [GatewayAllowance] = [
        .rule(GatewayAccessRule(methods: ["GET", "POST"], path: "/backend-api/codex/**", query: [:])),
    ]

    /// The `secrets.json` definition of the held login. The access token is
    /// minted by the refresh grant (OpenAI's answer has no `token_type`,
    /// so it is not required) and delivered only through the gateway, as a
    /// bearer header to `chatgpt.com/backend-api/codex`.
    public static func definition(description: String? = nil) -> SecretDefinition? {
        guard let upstream, let source = source(refreshToken: refreshItem) else { return nil }
        return SecretDefinition(
            name: secretName, description: description ?? "Codex (ChatGPT sign-in) login, refreshed by rv",
            source: .oauth(source),
            delivery: .gateway(SecretGatewayBinding(
                upstream: upstream, baseURLEnv: baseURLEnv, surfaces: [.header], allow: allow)))
    }

    /// The parts of the sign-in that are not secret: they shape the box's
    /// stand-in `auth.json`. Kept at `accountFile` beside rv's config.
    public struct Account: Sendable, Equatable {
        public let accountID: String
        public let planType: String?

        public init?(accountID: String, planType: String?) {
            guard safeClaim(accountID), planType.map(safeClaim) ?? true else { return nil }
            self.accountID = accountID
            self.planType = planType
        }

        public var encoded: Data {
            var object: [String: String] = ["accountID": accountID]
            if let planType { object["planType"] = planType }
            return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        }

        public init?(encoded data: Data) {
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                let account = object["accountID"] as? String
            else { return nil }
            self.init(accountID: account, planType: object["planType"] as? String)
        }
    }

    /// The box home's stand-in login file.
    public static let boxAuthPath = ".codex/auth.json"

    /// `<config>/logins/codex-account.json`.
    public static func accountFile(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent("logins", isDirectory: true)
            .appendingPathComponent("codex-account.json", isDirectory: false)
    }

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

        public var account: Account? { Account(accountID: accountID, planType: planType) }
    }

    public enum ImportFailure: Error, Sendable, Equatable, CustomStringConvertible {
        /// `"\(error)"` prints `message`, never the case name.
        public var description: String { message }

        case notJSON
        case notChatGPT
        case missing(String)
        /// The sign-in wrote no `auth.json` (or a link, or one too large).
        case noFile

        public var message: String {
            switch self {
            case .notJSON: "Codex's sign-in file could not be read"
            case .notChatGPT: "Codex signed in with an API key, not ChatGPT"
            case .missing(let field): "Codex's sign-in file has no \(field)"
            case .noFile: "Codex's sign-in wrote no login file"
            }
        }
    }

    /// Reads the `auth.json` rv's own sign-in just wrote under `signInHome`
    /// (a regular file, no link followed), then deletes it whatever it
    /// held: the refresh token's only home from here on is rv's key store.
    public static func takeSession(signInHome: URL) -> Result<Session, ImportFailure> {
        let path = signInHome.appendingPathComponent("auth.json", isDirectory: false).path
        defer { _ = unlink(path) }
        guard let data = BoxHomeStaging.readRegularFile(path, relative: "auth.json") else { return .failure(.noFile) }
        return importSession(data)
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
        let claims = (tokens["id_token"] as? String).map(authClaims)
        guard let account = (tokens["account_id"] as? String) ?? claims?.account, safeClaim(account)
        else { return .failure(.missing("account id")) }
        return .success(Session(refreshToken: refresh, accountID: account, planType: claims?.plan))
    }

    /// The account an access token rv minted names: OpenAI's access tokens
    /// carry the same `https://api.openai.com/auth` claims as the id token.
    /// For a sign-in whose account record is gone (``accountFile``), so
    /// boxes do not lose the login without a word. Host-side only.
    public static func account(fromReleased value: SecretValue) -> Account? {
        let token = OAuthAccessToken(value)?.token ?? value
        let claims = authClaims(String(decoding: token.bytes, as: UTF8.self))
        return claims.account.flatMap { Account(accountID: $0, planType: claims.plan) }
    }

    /// The account id and plan (a safe one, else none) in a token's
    /// `https://api.openai.com/auth` claims.
    static func authClaims(_ token: String) -> (account: String?, plan: String?) {
        let auth = jwtClaims(token)?["https://api.openai.com/auth"] as? [String: Any]
        let plan = (auth?["chatgpt_plan_type"] as? String).flatMap { safeClaim($0) ? $0 : nil }
        return (auth?["chatgpt_account_id"] as? String, plan)
    }

    /// The `oauth` source the gateway refreshes from, host-side. Nil only
    /// if the constant token URL failed to parse, which it never does.
    public static func source(refreshToken item: SecretKeychainItem) -> OAuthSource? {
        // OpenAI's answer to the refresh grant may leave out `token_type`.
        tokenURL.map {
            OAuthSource(
                tokenURL: $0, clientID: clientID, refreshToken: item, scope: "openid profile email",
                requireTokenType: false)
        }
    }

    /// The box's `~/.codex/auth.json`: both tokens are placeholders, the
    /// id token is unsigned (`unsignedJWT`) and carries only the account id
    /// and plan, and `last_refresh` is launch time so Codex does not try to
    /// refresh for days. A refresh it tries anyway sends only a placeholder.
    public static func boxAuthFile(
        accessPlaceholder: String, refreshPlaceholder: String, session: Session, now: Date
    ) -> Data? {
        session.account.flatMap {
            boxAuthFile(accessPlaceholder: accessPlaceholder, refreshPlaceholder: refreshPlaceholder, account: $0, now: now)
        }
    }

    /// The same file from the stored account alone: a launch never needs the refresh token.
    public static func boxAuthFile(
        accessPlaceholder: String, refreshPlaceholder: String, account session: Account, now: Date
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
    /// sign-in's bearer token and account id to rv's gateway. The login is
    /// read from the box's `auth.json` file only, never a keyring (on a Mac
    /// cage `auto` could find the user's own Codex entry).
    public static func boxConfig(user: String, baseURL: String) -> String {
        CodexConfigFile.routed(
            user, baseURL: baseURL, keyVariable: nil,
            topLevel: ["cli_auth_credentials_store = \"file\"", "forced_login_method = \"chatgpt\""])
    }

    // MARK: JWT, claims only

    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = base64URLDecoded(String(parts[1])) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `alg: none` and a fixed signature segment: it proves nothing and is
    /// worth nothing. Codex (0.174, `token_data.rs` `decode_jwt_payload`)
    /// refuses an id token with an empty segment, and an unreadable
    /// `auth.json` stops it at start, so the segment is never empty.
    static func unsignedJWT(claims: [String: Any]) -> String? {
        guard let header = try? JSONSerialization.data(withJSONObject: ["alg": "none", "typ": "JWT"], options: .sortedKeys),
            let body = try? JSONSerialization.data(withJSONObject: claims, options: .sortedKeys)
        else { return nil }
        return base64URL(header) + "." + base64URL(body) + "." + placeholderSignature
    }

    /// `rv-stand-in`, base64url: a signature segment that is not a signature.
    static let placeholderSignature = BoxHomeStage.codexStandInSignature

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

extension OAuthSource {
    /// rv's own ChatGPT sign-in (`rv auth codex login`): Codex's client, its
    /// token endpoint and rv's own refresh-token item. rv ran that sign-in in
    /// its own folder, so no other app holds this grant.
    var isRvsOwnGrant: Bool {
        refreshToken == CodexChatGPTLogin.refreshItem && clientID == CodexChatGPTLogin.clientID
            && tokenURL == CodexChatGPTLogin.tokenURL
    }
}
