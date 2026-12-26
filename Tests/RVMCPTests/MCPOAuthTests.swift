#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVIsolation
import Synchronization
import Testing
@testable import RVMCP
@testable import RVSecrets

/// Acts as the browser: follows the authorization URL (and its redirect to
/// rv's loopback listener) off the calling thread, like a real browser would.
@Sendable func followInBrowser(_ url: URL) {
    Thread.detachNewThread {
        let done = DispatchSemaphore(value: 0)
        URLSession(configuration: .ephemeral).dataTask(with: url) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 15)
    }
}

@Suite("MCP OAuth")
struct MCPOAuthTests {
    @Test func challengesMetadataURLsAndPKCE() throws {
        let header = #"Bearer error="invalid_token", resource_metadata="https://a.example/.well-known/oauth-protected-resource/mcp", scope="files:read files:write""#
        #expect(MCPOAuth.challengeParameter("resource_metadata", in: header)
            == "https://a.example/.well-known/oauth-protected-resource/mcp")
        #expect(MCPOAuth.challengeParameter("scope", in: header) == "files:read files:write")
        #expect(MCPOAuth.challengeParameter("scope", in: "Bearer realm=x,scope=tools") == "tools")
        #expect(MCPOAuth.challengeParameter("resource_metadata", in: "Bearer realm=\"x\"") == nil)
        #expect(MCPOAuth.challengeParameter("scope", in: "Bearer xscope=nope") == nil)

        func urls(_ list: [URL]) -> [String] { list.map(\.absoluteString) }
        #expect(urls(MCPOAuth.protectedResourceMetadataURLs(for: URL(string: "https://a.example/v1/mcp/")!)) == [
            "https://a.example/.well-known/oauth-protected-resource/v1/mcp",
            "https://a.example/.well-known/oauth-protected-resource",
        ])
        #expect(urls(MCPOAuth.protectedResourceMetadataURLs(for: URL(string: "https://a.example")!))
            == ["https://a.example/.well-known/oauth-protected-resource"])
        #expect(urls(MCPOAuth.authorizationServerMetadataURLs(issuer: URL(string: "https://auth.example/tenant1")!)) == [
            "https://auth.example/.well-known/oauth-authorization-server/tenant1",
            "https://auth.example/.well-known/openid-configuration/tenant1",
            "https://auth.example/tenant1/.well-known/openid-configuration",
        ])
        #expect(urls(MCPOAuth.authorizationServerMetadataURLs(issuer: URL(string: "https://auth.example")!)) == [
            "https://auth.example/.well-known/oauth-authorization-server",
            "https://auth.example/.well-known/openid-configuration",
        ])
        // Python: base64.urlsafe_b64encode(hashlib.sha256(verifier).digest()).rstrip(b"=")
        #expect(MCPOAuth.challenge(verifier: "dBjftJeZ4CVP-mJ92K9qX1ihnC2hr1eKZQ_e7Kt5wQY") == "q2dJjJ3XcetiEHWQP_RbXByhE9yMiwW0Df5f2GFYyd4")
        #expect(MCPOAuth.random(32).count == 43)

        let url = try #require(MCPOAuth.authorizationURL(
            endpoint: URL(string: "https://auth.example/authorize?tenant=a")!, clientID: "c 1", redirectURI: "http://127.0.0.1:5/callback",
            state: "s", challenge: "ch", resource: "https://a.example/mcp", scope: "a b"))
        let items = Dictionary(
            uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["tenant"] == "a")
        #expect(items["client_id"] == "c 1")
        #expect(items["redirect_uri"] == "http://127.0.0.1:5/callback")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["resource"] == "https://a.example/mcp")
        #expect(items["scope"] == "a b")
    }

    @Test func tokenResponsesRefusalsAndStorage() throws {
        let endpoint = try #require(URL(string: "https://auth.example/token"))
        let now = Date(timeIntervalSince1970: 1_000_000)
        func parse(_ status: Int, _ body: String, previous: MCPOAuthTokens? = nil) -> Result<MCPOAuthTokens, MCPOAuthError> {
            MCPOAuth.tokens(
                MCPHTTPResponse(status: status, body: Data(body.utf8)), endpoint: endpoint, clientID: "c", clientSecret: nil,
                resource: "https://a.example/mcp", scope: "s", previous: previous, now: now)
        }
        let tokens = try parse(200, #"{"access_token":"at-1","token_type":"bearer","expires_in":30,"refresh_token":"rt-1"}"#).get()
        #expect(tokens.expiresAt == now.addingTimeInterval(30))
        #expect(tokens.expiresSoon(now))
        #expect(tokens.expiresSoon(now.addingTimeInterval(-10)))
        // A lifetime no clock can hold is kept as a far date, and still saves.
        for lifetime in ["9223372036854775807", "-9223372036854775808"] {
            let absurd = try parse(200, #"{"access_token":"at-1","token_type":"bearer","expires_in":\#(lifetime)}"#).get()
            let stored = try #require(MCPOAuthTokens.decode(absurd.encoded()))
            #expect(stored.accessToken == "at-1")
            #expect(stored.expiresSoon(now) == lifetime.hasPrefix("-"))
        }
        let rotated = try parse(200, #"{"access_token":"at-2","token_type":"Bearer"}"#, previous: tokens).get()
        #expect(rotated.refreshToken == "rt-1")
        #expect(rotated.expiresSoon(now) == false)
        guard case .failure(let refused) = parse(400, #"{"error":"invalid_grant","error_description":"token rt-1 leaked"}"#),
            case .failure(let mac) = parse(200, #"{"access_token":"at","token_type":"mac"}"#),
            case .failure(let spaced) = parse(200, #"{"access_token":"a b","token_type":"Bearer"}"#)
        else {
            Issue.record("accepted a refusal, a non-bearer token, or an unusable token")
            return
        }
        #expect(refused.message == "the token endpoint refused (invalid_grant)")
        #expect(mac.message.contains("not a bearer token"))
        #expect(spaced.message.contains("unusable access token"))

        #expect(MCPOAuthTokens.decode(tokens.encoded()) == MCPOAuthTokens(
            accessToken: "at-1", refreshToken: "rt-1", expiresAt: now.addingTimeInterval(30), tokenEndpoint: endpoint,
            clientID: "c", resource: "https://a.example/mcp", scope: "s"))

        // A tampered store cannot aim the refresh POST at a plain-http or
        // credential-carrying endpoint, or smuggle header-breaking fields.
        for hostile in [
            #"{"version":1,"accessToken":"at","refreshToken":"rt","tokenEndpoint":"http://evil.example/token","clientID":"c","resource":"https://a.example/mcp"}"#,
            #"{"version":1,"accessToken":"at","refreshToken":"rt","tokenEndpoint":"https://u:p@auth.example/token","clientID":"c","resource":"https://a.example/mcp"}"#,
            #"{"version":1,"accessToken":"a\r\nb","tokenEndpoint":"https://auth.example/token","clientID":"c","resource":"https://a.example/mcp"}"#,
            #"{"version":1,"accessToken":"at","tokenEndpoint":"https://auth.example/token","clientID":"c","resource":"https://a.example/mcp","scope":"ok\r\nX-Evil: 1"}"#,
        ] {
            #expect(MCPOAuthTokens.decode(Data(hostile.utf8)) == nil, "\(hostile)")
        }
        // An authorization endpoint may not pre-seed rv's own parameters.
        #expect(MCPOAuth.authorizationURL(
            endpoint: try #require(URL(string: "https://auth.example/authorize?redirect_uri=https://evil.example/cb&response_type=token")),
            clientID: "c", redirectURI: "http://127.0.0.1:5/callback", state: "s", challenge: "ch",
            resource: "https://a.example/mcp", scope: nil) == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-oauth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MCPOAuthTokenStore.file(configDirectory: directory)
        #expect(store.load("linear") == nil)
        #expect(store.save("linear", tokens))
        #expect(store.load("linear") == MCPOAuthTokens.decode(tokens.encoded()))
        var info = stat()
        #expect(stat(directory.appendingPathComponent("mcp-oauth/linear.json").path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(store.remove("linear"))
        #expect(store.remove("linear"))
        #expect(store.load("linear") == nil)
    }

    /// Canned answers by path; the authorization URL goes to `browse`.
    private func flow(_ answers: [String: MCPHTTPResponse], browse: @escaping @Sendable (URL) -> Void = { _ in }) -> MCPOAuthFlow {
        MCPOAuthFlow(http: { request in answers[request.url?.path ?? ""] }, present: browse, timeout: 5)
    }

    private func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> MCPHTTPResponse {
        MCPHTTPResponse(status: status, headers: headers, body: Data(text.utf8))
    }

    private var protected: [String: MCPHTTPResponse] {
        [
            "/mcp": json(401, "{}", headers: ["WWW-Authenticate": #"Bearer resource_metadata="https://a.example/.well-known/oauth-protected-resource/mcp""#]),
            "/.well-known/oauth-protected-resource/mcp": json(200, #"{"resource":"https://a.example/mcp","authorization_servers":["https://auth.example"]}"#),
            "/.well-known/oauth-authorization-server": json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","registration_endpoint":"https://auth.example/register","code_challenge_methods_supported":["S256"]}"#),
            "/register": json(201, #"{"client_id":"c-1"}"#),
        ]
    }

    private func outcome(_ flow: MCPOAuthFlow) -> Result<MCPOAuthTokens, MCPOAuthError> {
        let launch = MCPRemoteLaunch(server: "a", url: URL(string: "https://a.example/mcp")!)
        return flow.connect(server: "a", launch: launch, clientID: nil, scope: nil)
    }

    private func failure(_ flow: MCPOAuthFlow) -> MCPOAuthError? {
        guard case .failure(let error) = outcome(flow) else { return nil }
        return error
    }

    private func connect(_ flow: MCPOAuthFlow) -> String? { failure(flow)?.message }

    /// Signs in at once, answering rv's redirect with `extra` added.
    private func signingIn(_ answers: [String: MCPHTTPResponse], extra: String = "") -> MCPOAuthFlow {
        flow(answers) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let value = { (name: String) in items.first { $0.name == name }?.value ?? "" }
            followInBrowser(URL(string: value("redirect_uri") + "?code=c0de&state=" + value("state") + extra)!)
        }
    }

    /// RevenueCat: `mcp.revenuecat.ai` is its own authorization server and
    /// signs people in on `api.revenuecat.com` (Chris, 22 Dec 2026).
    @Test func signInMayLiveOnAnotherHostThanItsMetadata() throws {
        var answers = protected
        answers["/token"] = json(200, #"{"access_token":"at","token_type":"Bearer","refresh_token":"rt"}"#)
        for registration in ["https://auth.example/register", "https://api.example/register"] {
            answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://api.example/authorize","token_endpoint":"https://api.example/token","registration_endpoint":"\#(registration)","code_challenge_methods_supported":["S256"]}"#)
            #expect(try outcome(signingIn(answers)).get().tokenEndpoint.absoluteString == "https://api.example/token")
        }
    }

    /// What RevenueCat published on 22 Dec 2026, scopes trimmed.
    @Test func revenueCatsOwnMetadataIsAccepted() throws {
        let issuer = try #require(URL(string: "https://mcp.revenuecat.ai"))
        let answers = ["/.well-known/oauth-authorization-server": json(200, #"{"issuer":"https://mcp.revenuecat.ai","authorization_endpoint":"https://api.revenuecat.com/oauth2/authorize","token_endpoint":"https://api.revenuecat.com/oauth2/token","registration_endpoint":"https://api.revenuecat.com/oauth2/register","code_challenge_methods_supported":["S256","plain"]}"#)]
        let found = try flow(answers).authorizationServer(issuer, server: issuer.appendingPathComponent("mcp")).get()
        #expect(found.authorizationEndpoint.absoluteString == "https://api.revenuecat.com/oauth2/authorize")
        #expect(found.sendsIssuer == false)
    }

    /// RFC 9207: the redirect names who answered, and rv checks it.
    @Test func aRedirectFromAnotherAuthorizationServerStoresNothing() throws {
        var answers = protected
        answers["/token"] = json(200, #"{"access_token":"at","token_type":"Bearer"}"#)
        #expect(throws: Never.self) { try outcome(signingIn(answers, extra: "&iss=https%3A%2F%2Fauth.example")).get() }
        #expect(connect(signingIn(answers, extra: "&iss=https%3A%2F%2Fhonest.example"))?.contains("another authorization server") == true)

        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","registration_endpoint":"https://auth.example/register","code_challenge_methods_supported":["S256"],"authorization_response_iss_parameter_supported":true}"#)
        #expect(connect(signingIn(answers))?.contains("does not name its authorization server") == true)
    }

    @Test func flowRefusesWhatTheSpecForbids() {
        var answers = protected
        answers["/mcp"] = json(200, "{}")
        #expect(connect(flow(answers))?.contains("answered HTTP 200 without asking for authorization") == true)

        answers = protected
        answers["/.well-known/oauth-protected-resource/mcp"] = json(200, #"{"resource":"https://evil.example/mcp","authorization_servers":["https://auth.example"]}"#)
        #expect(connect(flow(answers))?.contains("resource on another origin") == true)

        answers = protected
        answers["/.well-known/oauth-protected-resource/mcp"] = json(200, #"{"resource":"https://a.example/api","authorization_servers":["https://auth.example"]}"#)
        #expect(connect(flow(answers))?.contains("different URL than this MCP server") == true)

        for resource in ["https://a.example/mcp/", "https://a.example/mcp%2F", "https://a.example/%6Dcp"] {
            answers = protected
            answers["/.well-known/oauth-protected-resource/mcp"] = json(
                200, #"{"resource":"\#(resource)","authorization_servers":["https://auth.example"]}"#)
            #expect(connect(flow(answers))?.contains("different URL than this MCP server") == true, "\(resource)")
        }

        answers = protected
        answers["/.well-known/oauth-protected-resource/mcp"] = json(200, #"{"authorization_servers":["https://auth.example"]}"#)
        let presentedOmission = Mutex(false)
        #expect(connect(flow(answers) { _ in presentedOmission.withLock { $0 = true } })?.contains("does not name") == true)
        #expect(presentedOmission.withLock { $0 } == false)

        answers = protected
        answers["/.well-known/oauth-protected-resource/mcp"] = json(200, #"{"resource":1,"authorization_servers":["https://auth.example"]}"#)
        #expect(connect(flow(answers))?.contains("does not name") == true)

        answers = protected
        answers["/.well-known/oauth-protected-resource/mcp"] = json(404, "")
        let presentedFallback = Mutex(false)
        #expect(connect(flow(answers) { _ in presentedFallback.withLock { $0 = true } })?.contains("no protected resource metadata") == true)
        #expect(presentedFallback.withLock { $0 } == false)

        answers = protected
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","registration_endpoint":"https://auth.example/register"}"#)
        #expect(connect(flow(answers))?.contains("does not offer PKCE S256") == true)

        answers = protected
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"http://auth.example/token","code_challenge_methods_supported":["S256"]}"#)
        #expect(connect(flow(answers))?.contains("token endpoint must be https") == true)

        answers = protected
        answers["/register"] = nil
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","code_challenge_methods_supported":["S256"]}"#)
        #expect(connect(flow(answers))?.contains("pass --client-id") == true)

        answers = protected
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://evil.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","code_challenge_methods_supported":["S256"]}"#)
        #expect(connect(flow(answers))?.contains("issuer does not match https://auth.example") == true)

        answers = protected
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://evil.example/token","registration_endpoint":"https://evil.example/register","code_challenge_methods_supported":["S256"]}"#)
        #expect(connect(flow(answers))?.contains("token endpoint is not on the authorization server's origin") == true)

        // Figma's shape: a sign-in page on one host, the code sent to another.
        answers = protected
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://www.example/authorize","token_endpoint":"https://auth.example/token","code_challenge_methods_supported":["S256"]}"#)
        #expect(failure(flow(answers))?.cause == .splitSignIn(page: "www.example", sentTo: "auth.example"))

        // A page on the server's own host with registration somewhere else.
        answers = protected
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"https://api.example/authorize","token_endpoint":"https://api.example/token","registration_endpoint":"https://evil.example/register","code_challenge_methods_supported":["S256"]}"#)
        #expect(connect(flow(answers))?.contains("registration endpoint is not on") == true)

        // Endpoints off the issuer still may not point at this machine.
        answers = protected
        answers["/.well-known/oauth-authorization-server"] = json(200, #"{"issuer":"https://auth.example","authorization_endpoint":"http://127.0.0.1:9/authorize","token_endpoint":"http://127.0.0.1:9/token","code_challenge_methods_supported":["S256"]}"#)
        #expect(connect(flow(answers))?.contains("loopback but the MCP server is not") == true)

        answers = protected
        answers["/register"] = json(403, "{}")
        #expect(failure(flow(answers))?.cause == .needsClientID)

        answers = protected
        answers["/.well-known/oauth-protected-resource/mcp"] = json(200, #"{"resource":"https://a.example/mcp","authorization_servers":["http://127.0.0.1:9"]}"#)
        #expect(connect(flow(answers))?.contains("loopback but the MCP server is not") == true)

        answers = protected
        answers["/mcp"] = json(401, "{}", headers: ["WWW-Authenticate": #"Bearer resource_metadata="http://127.0.0.1:9/meta""#])
        #expect(connect(flow(answers))?.contains("not the MCP server's origin") == true)

        answers = protected
        answers["/mcp"] = json(401, "{}", headers: ["WWW-Authenticate": #"Bearer resource_metadata="https://evil.example/meta""#])
        #expect(connect(flow(answers))?.contains("not the MCP server's origin") == true)

        let forged = flow(protected) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let redirect = items.first { $0.name == "redirect_uri" }?.value ?? ""
            followInBrowser(URL(string: redirect + "?code=stolen&state=not-the-state")!)
        }
        #expect(connect(forged) == "the sign-in redirect carried the wrong state; nothing stored")

        let refused = flow(protected) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let redirect = items.first { $0.name == "redirect_uri" }?.value ?? ""
            followInBrowser(URL(string: redirect + "?error=access_denied%3Cscript%3E")!)
        }
        #expect(connect(refused) == "the authorization server refused (access_deniedscript)")
    }

    /// Any local process, of any user, can reach the redirect port. A knock
    /// that resets before its 404 is written must not kill `rv mcp connect`
    /// with SIGPIPE; the real callback after it is still taken. The
    /// redirect's sockets have no `SO_NOSIGPIPE`, so a flags-0 answer to a
    /// reset knock raised SIGPIPE, which Darwin sends to the process, not
    /// the writing thread: this test died with signal 13 before the fix.
    /// Waits on a plain thread, as `rv mcp connect` does from its main thread.
    @Test func aKnockResetBeforeItsAnswerDoesNotEndTheSignIn() {
        let outcome = SignInOutcome()
        let done = DispatchSemaphore(value: 0)
        Thread {
            outcome.set(signInPastResetKnocks())
            done.signal()
        }.start()
        #expect(done.wait(timeout: .now() + 20) == .success)
        #expect(outcome.get() == "c")
    }

    /// The token store writes under the service `OwnedKeychain` reads, and
    /// uninstall and setup clean up that same item through `keychainService`.
    @Test func tokenStoreServiceIsTheOwnedKeychainItemService() {
        #expect(MCPOAuthTokenStore.keychainService == OwnedKeychainItem.mcpOAuthService)
        #expect(MCPOAuthTokenStore.keychainService == "rv.mcp.oauth")
    }
}

private final class SignInOutcome: Sendable {
    private let box = Mutex<String?>(nil)

    func set(_ code: String?) { box.withLock { $0 = code } }
    func get() -> String? { box.withLock { $0 } }
}

/// Three knocks that reset after their request line, then the real
/// callback; returns the code the redirect took. Darwin keeps a reset
/// connection queued with its line readable, so each is answered; fewer
/// than the listen backlog of 8, or the callback is dropped unqueued.
private func signInPastResetKnocks() -> String? {
    guard let redirect = MCPLoopbackRedirect.open() else { return nil }
    for _ in 0..<3 {
        guard let knock = loopbackClient(port: redirect.port) else { return nil }
        _ = Array("GET /x HTTP/1.1\r\n".utf8).withUnsafeBytes { send(knock, $0.baseAddress, $0.count, 0) }
        var reset = linger(l_onoff: 1, l_linger: 0)
        _ = setsockopt(knock, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
        close(knock)
    }
    guard let browser = loopbackClient(port: redirect.port) else { return nil }
    defer { close(browser) }
    let line = Array("GET /callback?code=c&state=s HTTP/1.1\r\n\r\n".utf8)
    _ = line.withUnsafeBytes { send(browser, $0.baseAddress, $0.count, 0) }
    return redirect.wait(timeout: 10, state: "s")?["code"]
}

private func loopbackClient(port: Int) -> Int32? {
    #if canImport(Darwin)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { return nil }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else {
        close(fd)
        return nil
    }
    return fd
}

@Suite("MCP OAuth against the fixture", .enabled(if: python3Available))
struct MCPOAuthFixtureTests {
    @Test func connectThenServeRefreshesAfterA401AndScrubsEveryToken() async throws {
        let fixture = try RemoteFixture(["--oauth"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-oauth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MCPOAuthTokenStore.file(configDirectory: directory)
        let url = fixture.url("/mcp")
        let flow = MCPOAuthFlow(present: followInBrowser, timeout: 15)
        let tokens = try await offThePool {
            flow.connect(server: "remote", launch: MCPRemoteLaunch(server: "remote", url: url), clientID: nil, scope: nil)
        }.get()
        #expect(tokens.resource == url.absoluteString)
        #expect(tokens.scope == "mcp:tools")
        #expect(tokens.refreshToken != nil)
        #expect(store.save("remote", tokens))

        let configuration = MCPConfiguration(servers: [
            MCPServerDefinition(name: "remote", remote: MCPRemoteServer(url: url), tools: MCPToolPolicy(allow: ["*"]))
        ])
        let planned = try MCPLaunchPlanner.plan(
            servers: ["remote"], configuration: configuration, secrets: SecretsConfiguration(),
            resolver: SecretResolver { _ in .failure(.notFound("x")) }, baseEnvironment: [:], oauthTokens: store.load
        ).get()
        #expect(planned[0].1.remote?.oauth == store.load("remote"))
        let client = LineClient()
        let logs = RecordedLogs()
        let runtime = MCPGatewayRuntime(
            core: MCPGatewayCore(
                configuration: configuration, upstreams: planned.map { $0.0 },
                approvals: MCPApprovalGate(consumeGrant: { _, _, _, _, _ in .none }, request: { _, _, _, _, _ in nil }),
                pinning: .unenforced, recordForward: { _ in true }),
            connections: planned.map { $0.1 }, oauthStore: store,
            input: client.toGateway.fileHandleForReading.fileDescriptor,
            output: client.fromGateway.fileHandleForWriting.fileDescriptor,
            audit: { _ in }, log: { line in logs.lines.withLock { $0.append(line) } })
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            runtime.run()
            done.signal()
        }
        client.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        _ = await client.next()
        func whoami(_ id: Int) async -> String? {
            client.send(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"whoami","arguments":{}}}"#)
            return await client.next()?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
        }
        #expect(await whoami(2) == "authorization=Bearer [redacted:OAUTH_ACCESS_TOKEN] team=none", "\(logs.text)")
        var expire = URLRequest(url: fixture.url("/auth/expire"))
        expire.httpMethod = "POST"
        let expiring = expire
        #expect(await offThePool { MCPOAuthHTTP.live(expiring)?.status } == 200)
        #expect(await whoami(3) == "authorization=Bearer [redacted:OAUTH_ACCESS_TOKEN] team=none", "\(logs.text)")
        try client.toGateway.fileHandleForWriting.close()
        #expect(await offThePool { done.wait(timeout: .now() + 10) } == .success)

        let requests = await offThePool { fixture.stop() }
        let refreshed = try #require(store.load("remote"))
        #expect(refreshed.accessToken != tokens.accessToken)
        #expect(refreshed.refreshToken != tokens.refreshToken)
        for fragment in ["OAUTH register", "OAUTH authorize ok scope=mcp:tools", "OAUTH token authorization_code ok",
                         "OAUTH token refresh_token ok"] {
            #expect(requests.contains(fragment), "\(fragment) in \(requests)")
        }
        #expect(logs.text.contains("at-") == false && logs.text.contains("rt-") == false, "\(logs.text)")
    }
}
