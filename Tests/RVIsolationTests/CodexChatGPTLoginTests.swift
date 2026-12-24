import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

@Suite("CodexChatGPTLogin")
struct CodexChatGPTLoginTests {
    private static func idToken(account: String, plan: String) -> String {
        let claims: [String: Any] = [
            "email": "ada@example.com",
            "https://api.openai.com/auth": ["chatgpt_account_id": account, "chatgpt_plan_type": plan],
        ]
        let body = try! JSONSerialization.data(withJSONObject: claims)
        return "eyJhbGciOiJSUzI1NiJ9." + CodexChatGPTLogin.base64URL(body) + ".c2lnbmF0dXJlLWJ5dGVz"
    }

    @Test func importsRvsOwnSignIn() throws {
        let file = """
            {"auth_mode":"chatgpt","OPENAI_API_KEY":null,"last_refresh":"2026-12-01T00:00:00Z",
             "tokens":{"id_token":"\(Self.idToken(account: "acct_123", plan: "pro"))","access_token":"eyJaccess",
                       "refresh_token":"rt_REAL_refresh_token_value"}}
            """
        let session = try CodexChatGPTLogin.importSession(Data(file.utf8)).get()
        #expect(session == .init(refreshToken: "rt_REAL_refresh_token_value", accountID: "acct_123", planType: "pro"))
        #expect(CodexChatGPTLogin.importSession(Data(#"{"auth_mode":"apikey","tokens":{}}"#.utf8)) == .failure(.notChatGPT))
        #expect(CodexChatGPTLogin.importSession(Data(#"{"tokens":{"refresh_token":"rt"}}"#.utf8))
            == .failure(.missing("account id")))
        #expect(CodexChatGPTLogin.importSession(Data("[]".utf8)) == .failure(.notJSON))
    }

    @Test func boxAuthFileHoldsOnlyPlaceholdersAndAnUnsignedIdentity() throws {
        let session = CodexChatGPTLogin.Session(refreshToken: "rt_REAL", accountID: "acct_123", planType: "plus")
        let access = SecretPlaceholder.mint(prefix: "").text
        let refresh = SecretPlaceholder.mint(prefix: "").text
        let data = try #require(CodexChatGPTLogin.boxAuthFile(
            accessPlaceholder: access, refreshPlaceholder: refresh, session: session,
            now: Date(timeIntervalSince1970: 1_800_000_000)))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("rt_REAL") == false)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["auth_mode"] as? String == "chatgpt")
        #expect(object["last_refresh"] as? String == "2027-01-15T08:00:00Z")
        let tokens = try #require(object["tokens"] as? [String: String])
        #expect(tokens["access_token"] == access)
        #expect(tokens["refresh_token"] == refresh)
        let idToken = try #require(tokens["id_token"])
        #expect(idToken.split(separator: ".", omittingEmptySubsequences: false).last == "cnYtc3RhbmQtaW4", "a stand-in, not a signature")
        let claims = try #require(CodexChatGPTLogin.jwtClaims(idToken))
        #expect(Set(claims.keys) == ["https://api.openai.com/auth"], "no email or other personal claims")
    }

    /// N01: Codex 0.174 stopped ~8 s into `rv codex` with "failed to
    /// deserialize CLI auth … invalid credential JSON (line 8 …)": line 8 is
    /// `id_token`, whose empty signature segment Codex refuses. These are
    /// the rules `AuthDotJson` / `TokenData` / `decode_jwt_payload` apply
    /// (openai/codex rust-v0.174.0, `codex-rs/login/src/auth/storage.rs`
    /// and `token_data.rs`), checked on the file the box gets.
    @Test func boxAuthFileReadsAsCodex0174AuthDotJson() throws {
        let account = try #require(CodexChatGPTLogin.Account(accountID: "acct_123-abc", planType: "plus"))
        let data = try #require(CodexChatGPTLogin.boxAuthFile(
            accessPlaceholder: SecretPlaceholder.mint(prefix: "").text,
            refreshPlaceholder: SecretPlaceholder.mint(prefix: "").text, account: account,
            now: Date(timeIntervalSince1970: 1_800_000_000)))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        // `AuthDotJson`: only fields it knows, `OPENAI_API_KEY` null, a
        // known `auth_mode`, an RFC 3339 `last_refresh`.
        #expect(Set(object.keys).isSubset(of: ["auth_mode", "OPENAI_API_KEY", "tokens", "last_refresh"]))
        #expect(object["OPENAI_API_KEY"] is NSNull)
        #expect(object["auth_mode"] as? String == "chatgpt")
        let refreshed = try #require(object["last_refresh"] as? String)
        #expect(ISO8601DateFormatter().date(from: refreshed) != nil)
        // `TokenData`: three strings, `account_id` a string.
        let tokens = try #require(object["tokens"] as? [String: Any])
        #expect(Set(tokens.keys) == ["id_token", "access_token", "refresh_token", "account_id"])
        #expect(tokens["access_token"] is String && tokens["refresh_token"] is String)
        #expect(tokens["account_id"] as? String == "acct_123-abc")
        // `decode_jwt_payload`: header.payload.signature, none empty, the
        // payload URL-safe base64 with no padding, holding a JSON object.
        let idToken = try #require(tokens["id_token"] as? String)
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        try #require(parts.count == 3)
        #expect(parts.allSatisfy { $0.isEmpty == false }, "Codex 0.174 refuses an empty JWT segment")
        let urlSafe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        #expect(parts.allSatisfy { $0.allSatisfy(urlSafe.contains) }, "URL_SAFE_NO_PAD: no padding, no + or /")
        // `IdClaims.auth` (`AuthClaims`): string account id and plan; no
        // `chatgpt_account_is_fedramp` (it must be a bool when present).
        let claims = try #require(CodexChatGPTLogin.jwtClaims(idToken))
        let auth = try #require(claims["https://api.openai.com/auth"] as? [String: Any])
        #expect(auth["chatgpt_account_id"] as? String == "acct_123-abc")
        #expect(auth["chatgpt_plan_type"] as? String == "plus")
        #expect(Set(auth.keys) == ["chatgpt_account_id", "chatgpt_plan_type"])
    }

    @Test func boxConfigUsesTheSignInNotAnEnvKey() {
        let config = CodexChatGPTLogin.boxConfig(user: "", baseURL: "http://127.0.0.1:4400/s/RV_CODEX_ACCESS_TOKEN")
        #expect(config.contains("requires_openai_auth = true"))
        #expect(config.contains("env_key") == false)
        #expect(config.contains("base_url = \"http://127.0.0.1:4400/s/RV_CODEX_ACCESS_TOKEN\""))
    }

    @Test func refreshHappensHostSideFromRvsOwnItem() throws {
        let item = SecretKeychainItem(service: "rv.logins", account: "codex")
        let source = try #require(CodexChatGPTLogin.source(refreshToken: item))
        #expect(source.tokenURL.host == "auth.openai.com")
        #expect(source.refreshToken == item)
        #expect(CodexChatGPTLogin.signInHome(configDirectory: URL(fileURLWithPath: "/Users/ada/.config/rv")).path
            == "/Users/ada/.config/rv/logins/codex")
    }
    /// A sign-in whose account record is gone (build 14b, 20 Dec 2026:
    /// Codex and OpenCode boxes both started without it, silently): the
    /// account comes back from an access token rv minted, bare or in the
    /// `{"access_token": …}` shape an oauth source resolves to.
    @Test func theAccountComesBackFromAMintedAccessToken() throws {
        let token = Self.idToken(account: "acct_7", plan: "pro")
        let expected = CodexChatGPTLogin.Account(accountID: "acct_7", planType: "pro")
        #expect(CodexChatGPTLogin.account(fromReleased: try #require(SecretValue(token))) == expected)
        let wrapped = try #require(OAuthAccessToken.encode(token: token, expires: Date(timeIntervalSince1970: 2_000_000_000)))
        #expect(CodexChatGPTLogin.account(fromReleased: wrapped) == expected)
        #expect(CodexChatGPTLogin.account(fromReleased: try #require(SecretValue("sk-not-a-jwt"))) == nil)
        let unsafe = Self.idToken(account: "acct 7; rm", plan: "pro")
        #expect(CodexChatGPTLogin.account(fromReleased: try #require(SecretValue(unsafe))) == nil)
    }
}
