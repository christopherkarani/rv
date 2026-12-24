import Foundation

/// rv's own ChatGPT sign-in (`rv auth codex login`): Codex's client, its
/// token endpoint and rv's own refresh-token item. rv ran that sign-in in its
/// own folder, so no other app holds this grant (`CodexChatGPTLogin` in
/// RVIsolation, which runs it).
package enum CodexGrant {
    package static let refreshItem = SecretKeychainItem(
        service: SecretKeychain.service, account: "RV_CODEX_REFRESH_TOKEN")
    package static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")
    package static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
}

extension OAuthSource {
    /// This is ``CodexGrant``: rv is the only holder of its refresh token.
    package var isRvsOwnGrant: Bool {
        refreshToken == CodexGrant.refreshItem && clientID == CodexGrant.clientID && tokenURL == CodexGrant.tokenURL
    }
}
