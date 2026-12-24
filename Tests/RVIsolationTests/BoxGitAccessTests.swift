import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

@Suite("BoxGitAccess")
struct BoxGitAccessTests {
    @Test(arguments: [
        "https://github.com/acme/app.git", "https://github.com/acme/app", "https://github.com/acme/app/",
        "git@github.com:acme/app.git", "git@github.com:acme/app", "ssh://git@github.com/acme/app.git",
        "ssh://git@github.com:22/acme/app", "git://github.com/acme/app.git",
        "https://x-access-token:ghp_leaked@github.com/acme/app.git", "https://GitHub.com/acme/app.git",
    ])
    func everySpellingNamesOneRepository(_ url: String) throws {
        let remote = try #require(GitHubRemote(remoteURL: url))
        #expect(remote == GitHubRemote(owner: "acme", repo: "app"))
        #expect(remote.httpsURL == "https://github.com/acme/app.git")
    }

    @Test(arguments: [
        "https://gitlab.com/acme/app.git", "https://github.com/acme", "https://github.com/acme/app/tree/main",
        "https://github.com/../app", "git@github.com.evil.example:acme/app.git", "https://github.com:8443/acme/app",
        "file:///tmp/app", "/srv/git/app.git", "http://github.com/acme/app",
    ])
    func otherRemotesAreNotGitHubProjects(_ url: String) {
        #expect(GitHubRemote(remoteURL: url) == nil)
    }

    @Test func bindingPinsThisRepositoryForFetchAndPush() throws {
        let remote = try #require(GitHubRemote(owner: "acme", repo: "app"))
        let binding = try #require(BoxGitAccess.binding(remote))
        #expect(binding.upstream.absoluteString == "https://github.com/acme/app.git")
        let base = "/acme/app.git"
        func permits(_ method: String, _ remainder: String) throws -> Bool {
            // The gateway refuses a target it cannot route before any rule.
            guard let route = GatewayRoute(target: "/s/\(BoxGitAccess.secretName)" + remainder) else { return false }
            return GatewayAccess.refusal(binding.rules, method: method, route: route, basePath: base) == nil
        }
        #expect(try permits("GET", "/info/refs?service=git-upload-pack"))
        #expect(try permits("POST", "/git-upload-pack"))
        // Push is allowed by the rules; the gateway spends it only under the edge table.
        #expect(try permits("GET", "/info/refs?service=git-receive-pack"))
        #expect(try permits("POST", "/git-receive-pack"))
        #expect(try permits("POST", "/../other.git/git-receive-pack") == false)
        #expect(try permits("GET", "/../other.git/info/refs?service=git-upload-pack") == false)
        #expect(try permits("GET", "/objects/info/packs") == false)
    }

    @Test func gitconfigRewritesSshAndHttpsToTheGateway() throws {
        let remote = try #require(GitHubRemote(owner: "acme", repo: "app"))
        let placeholder = "rvph_" + String(repeating: "c", count: 32)
        let text = BoxGitAccess.gitconfig(
            identity: (name: "Ada Lovelace", email: "ada@example.com"), remote: remote,
            gatewayURL: "http://127.0.0.1:4200/s/RV_GIT_GITHUB", placeholder: placeholder)
        #expect(text.contains("[user]\n\tname = Ada Lovelace\n\temail = ada@example.com\n"))
        #expect(text.contains("\tgpgsign = false"))
        #expect(text.contains("[url \"http://127.0.0.1:4200/s/RV_GIT_GITHUB\"]"))
        for spelling in ["git@github.com:acme/app.git", "ssh://git@github.com/acme/app", "https://github.com/acme/app.git"] {
            #expect(text.contains("\tinsteadOf = \(spelling)\n"), "\(spelling)")
        }
        let header = try #require(text.split(separator: "\n").first { $0.contains("extraHeader") })
        let encoded = try #require(header.split(separator: " ").last)
        let decoded = try #require(Data(base64Encoded: String(encoded)))
        #expect(String(decoding: decoded, as: UTF8.self) == "x-access-token:\(placeholder)")
        #expect(text.contains("[http \"http://127.0.0.1:4200/s/RV_GIT_GITHUB\"]"), "the header goes to the gateway URL only")
    }

    @Test func gitsBasicPasswordIsSwappedOnlyForThisRepository() throws {
        let remote = try #require(GitHubRemote(owner: "acme", repo: "app"))
        let binding = try #require(BoxGitAccess.binding(remote))
        let key = SecretPlaceholder.mint(prefix: "")
        let basic = Data("x-access-token:\(key.text)".utf8).base64EncodedString()
        func apply(_ target: String) throws -> Result<GatewayRequestHead, GatewayRefusal> {
            let request = "GET \(target) HTTP/1.1\r\nAuthorization: Basic \(basic)"
            let parsed = try #require(GatewayRequestHead.parse(Array(request.utf8)))
            let route = try #require(GatewayRoute(target: parsed.target))
            return GatewaySubstitution.apply(parsed, route: route) {
                $0 == key.token
                    ? GatewaySubstitution.Live(
                        token: key.token, secret: BoxGitAccess.secretName, prefix: "",
                        value: SecretValue("ghp_REALtoken")!, surfaces: binding.surfaces, rules: binding.rules,
                        basePath: "/acme/app.git")
                    : nil
            }.map(\.head)
        }
        let fetched = try apply("/s/RV_GIT_GITHUB/info/refs?service=git-upload-pack").get()
        #expect(fetched.header("Authorization") == "Basic " + Data("x-access-token:ghp_REALtoken".utf8).base64EncodedString())
        guard case .failure = try apply("/s/RV_GIT_GITHUB/objects/info/packs") else {
            Issue.record("a path outside the rules must not get the token")
            return
        }
    }
}
