import Foundation
import Testing
@testable import RVIsolation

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
        #expect(idToken.hasSuffix("."), "no signature")
        let claims = try #require(CodexChatGPTLogin.jwtClaims(idToken))
        #expect(Set(claims.keys) == ["https://api.openai.com/auth"], "no email or other personal claims")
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
}
