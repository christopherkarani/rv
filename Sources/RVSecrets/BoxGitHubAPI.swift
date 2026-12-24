import Foundation

/// gh in the box VM (decided 2026-12-09): gh uses the GitHub login rv
/// holds, as a stand-in token, and every call goes through rv's gateway to
/// `api.github.com` (REST and GraphQL), where the GitHub edge rules decide:
/// reads pass, a push or merge to the default branch, a release tag and
/// any write to a repo other than the project's remote ask, deleting the
/// default branch or the repo stops. The login stays on the Mac.
///
/// The box home gets gh's config (``files(placeholder:socket:)``): the
/// stand-in as gh's token and ``BoxGitHubRelay/guestSocket`` as its
/// `http_unix_socket`, which rv-microvm relays to the gateway.
public enum BoxGitHubAPI {
    public static let secretName = BoxGitHubRelay.secretName
    public static let baseURLEnv = "RV_GH_GITHUB_URL"

    /// The stored secret for gh in boxes, defined from the GitHub login
    /// (`GITHUB_TOKEN`): the same key-store item, delivered only through the
    /// gateway to `api.github.com`. A write is spent only under the GitHub
    /// edge rules a box launch turns on (`guardEdge`); without them the
    /// gateway refuses every call but a read. Nil unless the login is held
    /// in rv's key store.
    public static func definition(sharing login: SecretDefinition) -> SecretDefinition? {
        guard case .keychain = login.source, let upstream = URL(string: "https://api.github.com") else { return nil }
        return SecretDefinition(
            name: secretName, description: "gh in boxes, from the GitHub login; GitHub edge rules decide each write",
            source: login.source,
            delivery: .gateway(SecretGatewayBinding(
                upstream: upstream, baseURLEnv: baseURLEnv, surfaces: [.header],
                allow: [.rule(GatewayAccessRule(methods: nil, path: "/**", query: [:]))])))
    }

    /// Whether this entry is gh's box key with no edge rules reading it:
    /// then only reads go through (fail closed).
    static func refusesUnguarded(secret: String, edge: GatewayEdgeTable?, method: String) -> Bool {
        secret == secretName && edge == nil && ["GET", "HEAD", "OPTIONS"].contains(method.uppercased()) == false
    }
}
