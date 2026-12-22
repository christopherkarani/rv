#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVDomain
import RVFileStore
import RVIsolation
import Synchronization

/// What `rv mcp connect` stored for one server, including what a refresh needs.
public struct MCPOAuthTokens: Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var tokenEndpoint: URL
    public var clientID: String
    public var clientSecret: String?
    public var resource: String
    public var scope: String?

    public init(
        accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil, tokenEndpoint: URL, clientID: String,
        clientSecret: String? = nil, resource: String, scope: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.tokenEndpoint = tokenEndpoint
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.resource = resource
        self.scope = scope
    }

    /// Refresh a minute early so a request does not race the expiry.
    func expiresSoon(_ now: Date) -> Bool {
        expiresAt.map { $0.timeIntervalSince(now) < 60 } ?? false
    }

    public func encoded() -> Data {
        var object = JSONObject()
        object["version"] = .int(1)
        object["accessToken"] = .string(accessToken)
        if let refreshToken { object["refreshToken"] = .string(refreshToken) }
        if let expiresAt { object["expiresAt"] = .int(Int(expiresAt.timeIntervalSince1970)) }
        object["tokenEndpoint"] = .string(tokenEndpoint.absoluteString)
        object["clientID"] = .string(clientID)
        if let clientSecret { object["clientSecret"] = .string(clientSecret) }
        object["resource"] = .string(resource)
        if let scope { object["scope"] = .string(scope) }
        return Data(JSONValue.object(object).compactText.utf8)
    }

    /// A stored token blob is revalidated on load, never trusted as written:
    /// a tampered or copied store must not aim the refresh POST (which
    /// carries the refresh token and client secret) at an endpoint D22
    /// would refuse, and every field that reaches a header, the audit log,
    /// or an error message is bounded printable ASCII.
    public static func decode(_ data: Data) -> MCPOAuthTokens? {
        guard let root = try? JSONValue.parse(data), root["version"]?.intValue == 1,
            let access = root["accessToken"]?.stringValue, let endpoint = root["tokenEndpoint"]?.stringValue.flatMap(URL.init(string:)),
            let clientID = root["clientID"]?.stringValue, let resource = root["resource"]?.stringValue
        else { return nil }
        func usable(_ text: String?, maximum: Int) -> Bool {
            guard let text else { return true }
            return text.utf8.count <= maximum && text.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) || $0.value == 0x20 }
        }
        // Fields that only ever travel percent-encoded in a form body (never
        // raw in a header or log line) may hold non-ASCII — an IDN resource
        // or a Unicode client secret issued verbatim must not read as
        // corruption and silently log the user out. Controls still refuse.
        func formUsable(_ text: String?, maximum: Int) -> Bool {
            guard let text else { return true }
            return text.utf8.count <= maximum && text.unicodeScalars.allSatisfy {
                $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
            }
        }
        let refresh = root["refreshToken"]?.stringValue
        let scope = root["scope"]?.stringValue
        guard MCPRemoteServer.endpointProblem(endpoint) == nil,
            usable(access, maximum: 16 * 1024), access.isEmpty == false,
            usable(refresh, maximum: 16 * 1024),
            usable(clientID, maximum: 512), clientID.isEmpty == false,
            formUsable(root["clientSecret"]?.stringValue, maximum: 4096),
            usable(scope, maximum: 1024), formUsable(resource, maximum: 2048)
        else { return nil }
        return MCPOAuthTokens(
            accessToken: access, refreshToken: refresh,
            expiresAt: root["expiresAt"]?.intValue.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            tokenEndpoint: endpoint, clientID: clientID, clientSecret: root["clientSecret"]?.stringValue, resource: resource,
            scope: scope)
    }
}

public struct MCPOAuthError: Error, Sendable, Equatable {
    /// Whose move it is, for the screen that says so.
    public enum Cause: Sendable, Equatable {
        /// The server's own sign-in setup; trying again changes nothing.
        case serverSetup
        /// The code from the page on `page` would go to `sentTo`.
        case splitSignIn(page: String, sentTo: String)
        /// It signs in only apps it already knows.
        case needsClientID
        case notNeeded
        /// Nothing answers at its address, or nothing is there.
        case unreachable
        /// Nobody finished signing in on the page in time.
        case notFinished
        /// A refusal or a broken answer: another try can work.
        case tryAgain
    }

    /// For logs and tests; a person reads `cause` through RVCLI.
    public var message: String
    public var cause: Cause

    public init(_ message: String, cause: Cause = .tryAgain) {
        self.message = message
        self.cause = cause
    }
}

public struct MCPHTTPResponse: Sendable, Equatable {
    public var status: Int
    /// Lowercased names.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        self.body = body
    }
}

public typealias MCPHTTPClient = @Sendable (URLRequest) -> MCPHTTPResponse?

public enum MCPOAuthHTTP {
    static let maximumBodyBytes = 1024 * 1024

    /// No cookies, cache, or redirects; nil on a network error, timeout, or a body over 1 MiB.
    /// The body accumulates through the delegate and the task is cancelled
    /// the moment it passes the cap, so a hostile endpoint cannot make
    /// URLSession buffer an unbounded response before the check runs.
    public static let live: MCPHTTPClient = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        let delegate = MCPBoundedOneShot(limit: maximumBodyBytes)
        let session = URLSession(
            configuration: configuration, delegate: delegate, delegateQueue: MCPHTTPExchange.delegateQueue("rv.mcp.oauth"))
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request).resume()
        let timeout = request.timeoutInterval > 0 ? request.timeoutInterval : 30
        guard delegate.done.wait(timeout: .now() + timeout + 1) == .success else { return nil }
        return delegate.result.withLock { $0 }
    }

}


/// OAuth 2.1 pieces the MCP authorization spec uses: protected-resource
/// metadata (RFC 9728), authorization-server metadata (RFC 8414), PKCE S256
/// (RFC 7636), dynamic client registration (RFC 7591), resource indicators
/// (RFC 8707).
public enum MCPOAuth {
    static let timeout: TimeInterval = 30

    /// `resource_metadata` from a `WWW-Authenticate: Bearer ...` challenge.
    public static func challengeParameter(_ name: String, in header: String) -> String? {
        var rest = Substring(header)
        while let range = rest.range(of: name + "=", options: .caseInsensitive) {
            let before = rest[..<range.lowerBound].last
            rest = rest[range.upperBound...]
            guard before == nil || before == " " || before == "," else { continue }
            if rest.first == "\"" {
                let body = rest.dropFirst()
                guard let end = body.firstIndex(of: "\"") else { return nil }
                return String(body[..<end])
            }
            return String(rest.prefix { $0 != "," && $0 != " " })
        }
        return nil
    }

    /// RFC 9728 §3.1: the well-known segment goes between the host and the
    /// path; the root form follows as a fallback.
    public static func protectedResourceMetadataURLs(for server: URL) -> [URL] {
        wellKnown("oauth-protected-resource", for: server)
    }

    /// RFC 8414 §3.1 for path issuers, then OpenID Connect discovery.
    public static func authorizationServerMetadataURLs(issuer: URL) -> [URL] {
        var urls = wellKnown("oauth-authorization-server", for: issuer).prefix(1) + wellKnown("openid-configuration", for: issuer).prefix(1)
        let path = trimmedPath(issuer)
        if path.isEmpty == false, var components = URLComponents(url: issuer, resolvingAgainstBaseURL: false) {
            components.path = path + "/.well-known/openid-configuration"
            components.query = nil
            if let url = components.url { urls.append(url) }
        }
        return Array(urls)
    }

    static func wellKnown(_ name: String, for url: URL) -> [URL] {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        components.query = nil
        components.fragment = nil
        let path = trimmedPath(url)
        var urls: [URL] = []
        components.path = "/.well-known/\(name)" + path
        if let first = components.url { urls.append(first) }
        if path.isEmpty == false {
            components.path = "/.well-known/\(name)"
            if let root = components.url { urls.append(root) }
        }
        return urls
    }

    static func trimmedPath(_ url: URL) -> String {
        var path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Scheme, host, port, and the exact percent-encoded path and query.
    /// Trailing slashes and `%` escapes are different resources. Discovery
    /// still uses `trimmedPath`; this check does not.
    static func sameResource(_ lhs: URL, _ rhs: URL) -> Bool {
        guard MCPHTTPExchange.sameOrigin(lhs, rhs) else { return false }
        let left = URLComponents(url: lhs, resolvingAgainstBaseURL: false)
        let right = URLComponents(url: rhs, resolvingAgainstBaseURL: false)
        return left?.percentEncodedPath == right?.percentEncodedPath
            && left?.percentEncodedQuery == right?.percentEncodedQuery
    }

    public static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func random(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL((0..<count).map { _ in generator.next() })
    }

    public static func challenge(verifier: String) -> String {
        base64URL(RVDigest.sha256(Array(verifier.utf8)))
    }

    static let queryValue: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    static func encode(_ pairs: [(String, String)]) -> String {
        pairs.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: queryValue) ?? "")"
        }.joined(separator: "&")
    }

    /// Query names an authorization endpoint may not pre-seed: rv appends its
    /// own values, and a first-wins server would honor the preset ones.
    static let reservedAuthorizationParameters: Set<String> = [
        "response_type", "client_id", "redirect_uri", "state", "code_challenge", "code_challenge_method", "resource", "scope",
    ]

    public static func authorizationURL(
        endpoint: URL, clientID: String, redirectURI: String, state: String, challenge: String, resource: String,
        scope: String?
    ) -> URL? {
        if let items = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)?.queryItems,
            items.contains(where: { reservedAuthorizationParameters.contains($0.name.lowercased()) })
        {
            return nil
        }
        var pairs = [
            ("response_type", "code"), ("client_id", clientID), ("redirect_uri", redirectURI), ("state", state),
            ("code_challenge", challenge), ("code_challenge_method", "S256"), ("resource", resource),
        ]
        if let scope, scope.isEmpty == false { pairs.append(("scope", scope)) }
        let query = encode(pairs)
        let base = endpoint.absoluteString
        return URL(string: base + (base.contains("?") ? "&" : "?") + query)
    }

    static func jsonRequest(_ url: URL, method: String = "GET", body: JSONValue? = nil) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.compactText.utf8)
        }
        return request
    }

    static func tokenRequest(_ endpoint: URL, _ pairs: [(String, String)], clientID: String, clientSecret: String?) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var all = pairs + [("client_id", clientID)]
        if let clientSecret { all.append(("client_secret", clientSecret)) }
        request.httpBody = Data(encode(all).utf8)
        return request
    }

    /// RFC 6749 §5.1 success, or the `error` code from §5.2 (never the description, which servers may fill with anything).
    static func tokens(
        _ response: MCPHTTPResponse?, endpoint: URL, clientID: String, clientSecret: String?, resource: String, scope: String?,
        previous: MCPOAuthTokens?, now: Date
    ) -> Result<MCPOAuthTokens, MCPOAuthError> {
        guard let response else { return .failure(MCPOAuthError("the token endpoint did not answer")) }
        let json = try? JSONValue.parse(response.body)
        guard response.status == 200, let access = json?["access_token"]?.stringValue, access.isEmpty == false else {
            let code = json?["error"]?.stringValue.map(safeCode) ?? "HTTP \(response.status)"
            return .failure(MCPOAuthError("the token endpoint refused (\(code))"))
        }
        guard json?["token_type"]?.stringValue?.lowercased() == "bearer" else {
            return .failure(MCPOAuthError("the token endpoint returned a token that is not a bearer token"))
        }
        guard access.utf8.count <= 16 * 1024, access.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else {
            return .failure(MCPOAuthError("the token endpoint returned an unusable access token"))
        }
        let lifetime = json?["expires_in"]?.intValue
        return .success(MCPOAuthTokens(
            accessToken: access, refreshToken: json?["refresh_token"]?.stringValue ?? previous?.refreshToken,
            expiresAt: lifetime.map { now.addingTimeInterval(TimeInterval($0)) }, tokenEndpoint: endpoint, clientID: clientID,
            clientSecret: clientSecret, resource: resource, scope: json?["scope"]?.stringValue ?? scope))
    }

    static func safeCode(_ text: String) -> String {
        String(text.prefix(64).filter { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) })
    }

    public static func refresh(_ tokens: MCPOAuthTokens, http: MCPHTTPClient, now: Date) -> Result<MCPOAuthTokens, MCPOAuthError> {
        guard MCPRemoteServer.endpointProblem(tokens.tokenEndpoint) == nil else {
            return .failure(MCPOAuthError("the stored token endpoint is not one rv will POST credentials to; run `rv mcp fix`"))
        }
        guard let refreshToken = tokens.refreshToken else { return .failure(MCPOAuthError("no refresh token; run `rv mcp fix`")) }
        var pairs = [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("resource", tokens.resource)]
        if let scope = tokens.scope { pairs.append(("scope", scope)) }
        let request = tokenRequest(tokens.tokenEndpoint, pairs, clientID: tokens.clientID, clientSecret: tokens.clientSecret)
        return Self.tokens(
            http(request), endpoint: tokens.tokenEndpoint, clientID: tokens.clientID, clientSecret: tokens.clientSecret,
            resource: tokens.resource, scope: tokens.scope, previous: tokens, now: now)
    }
}

/// `rv mcp connect`: discovery, registration, the browser round trip on a
/// loopback redirect, and the code exchange. Every endpoint must pass D22.
public struct MCPOAuthFlow: Sendable {
    public var http: MCPHTTPClient
    /// Shows (and may open) the authorization URL.
    public var present: @Sendable (URL) -> Void
    public var timeout: TimeInterval
    public var clock: @Sendable () -> Date

    public init(
        http: @escaping MCPHTTPClient = MCPOAuthHTTP.live, present: @escaping @Sendable (URL) -> Void,
        timeout: TimeInterval = 300, clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.http = http
        self.present = present
        self.timeout = timeout
        self.clock = clock
    }

    struct ServerMetadata {
        /// As the metadata spells it, for `iss` (RFC 9207 §2.4).
        var issuer: String
        /// The server promises `iss` on every redirect.
        var sendsIssuer: Bool
        var authorizationEndpoint: URL
        var tokenEndpoint: URL
        var registrationEndpoint: URL?
    }

    public func connect(
        server: String, launch: MCPRemoteLaunch, clientID: String?, scope requested: String?
    ) -> Result<MCPOAuthTokens, MCPOAuthError> {
        var challenge: (metadata: URL?, scope: String?) = (nil, nil)
        if launch.transport == .http {
            switch probe(launch) {
            case .failure(let error): return .failure(error)
            case .success(let found): challenge = found
            }
        }
        let resourceMetadata: (resource: String, issuer: URL, scopes: String?)
        switch protectedResource(server: launch.url, hinted: challenge.metadata) {
        case .failure(let error): return .failure(error)
        case .success(let found): resourceMetadata = found
        }
        let metadata: ServerMetadata
        switch authorizationServer(resourceMetadata.issuer, server: launch.url) {
        case .failure(let error): return .failure(error)
        case .success(let found): metadata = found
        }
        guard let listener = MCPLoopbackRedirect.open() else {
            return .failure(MCPOAuthError("could not listen on 127.0.0.1 for the sign-in redirect"))
        }
        let redirectURI = "http://127.0.0.1:\(listener.port)/callback"
        let client: (id: String, secret: String?)
        if let clientID {
            client = (clientID, nil)
        } else {
            switch register(metadata.registrationEndpoint, redirectURI: redirectURI) {
            case .failure(let error): return .failure(error)
            case .success(let registered): client = registered
            }
        }
        let scope = requested ?? challenge.scope ?? resourceMetadata.scopes
        let verifier = MCPOAuth.random(32)
        let state = MCPOAuth.random(16)
        guard let url = MCPOAuth.authorizationURL(
            endpoint: metadata.authorizationEndpoint, clientID: client.id, redirectURI: redirectURI, state: state,
            challenge: MCPOAuth.challenge(verifier: verifier), resource: resourceMetadata.resource, scope: scope)
        else { return .failure(MCPOAuthError("could not build the authorization URL")) }
        present(url)
        guard let callback = listener.wait(timeout: timeout, state: state) else {
            return .failure(MCPOAuthError("no sign-in arrived within \(Int(timeout)) seconds", cause: .notFinished))
        }
        // RFC 9207: an answer another authorization server gave is not used.
        if let issuer = callback["iss"], issuer != metadata.issuer {
            return .failure(MCPOAuthError("the sign-in redirect came from another authorization server; nothing stored", cause: .serverSetup))
        }
        if callback["iss"] == nil, metadata.sendsIssuer {
            return .failure(MCPOAuthError("the sign-in redirect does not name its authorization server; nothing stored", cause: .serverSetup))
        }
        if let error = callback["error"] {
            return .failure(MCPOAuthError("the authorization server refused (\(MCPOAuth.safeCode(error)))"))
        }
        guard callback["state"] == state else {
            return .failure(MCPOAuthError("the sign-in redirect carried the wrong state; nothing stored"))
        }
        guard let code = callback["code"], code.isEmpty == false else {
            return .failure(MCPOAuthError("the sign-in redirect carried no code"))
        }
        let request = MCPOAuth.tokenRequest(
            metadata.tokenEndpoint,
            [
                ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI), ("code_verifier", verifier),
                ("resource", resourceMetadata.resource),
            ],
            clientID: client.id, clientSecret: client.secret)
        return MCPOAuth.tokens(
            http(request), endpoint: metadata.tokenEndpoint, clientID: client.id, clientSecret: client.secret,
            resource: resourceMetadata.resource, scope: scope, previous: nil, now: clock())
    }

    /// An unauthenticated initialize: the 401 names the metadata and scope.
    func probe(_ launch: MCPRemoteLaunch) -> Result<(metadata: URL?, scope: String?), MCPOAuthError> {
        let body = JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .int(1), "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string(MCPGatewayCore.upstreamVersion), "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("rv"), "version": .string("1")]),
            ]),
        ])
        var headers = launch.headers
        headers["Authorization"] = nil
        var request = MCPHTTPExchange.request(
            url: launch.url, method: "POST", headers: headers, sessionID: nil, protocolVersion: nil, body: Data(body.compactText.utf8))
        request.timeoutInterval = MCPOAuth.timeout
        guard let response = http(request) else { return .failure(MCPOAuthError("\(launch.url.absoluteString) did not answer", cause: .unreachable)) }
        guard response.status == 401 else {
            return .failure(MCPOAuthError(
                "\(launch.server) answered HTTP \(response.status) without asking for authorization; it does not need `rv mcp connect`",
                cause: response.status < 300 ? .notNeeded : response.status == 404 || response.status >= 500 ? .unreachable : .tryAgain))
        }
        let header = response.headers["www-authenticate"] ?? ""
        let metadata = MCPOAuth.challengeParameter("resource_metadata", in: header).flatMap(URL.init(string:))
        return .success((metadata, MCPOAuth.challengeParameter("scope", in: header)))
    }

    func protectedResource(server: URL, hinted: URL?) -> Result<(resource: String, issuer: URL, scopes: String?), MCPOAuthError> {
        if let hinted {
            if let problem = MCPRemoteServer.endpointProblem(hinted) {
                return .failure(MCPOAuthError("resource metadata URL \(problem)", cause: .serverSetup))
            }
            guard MCPHTTPExchange.sameOrigin(hinted, server) else {
                return .failure(MCPOAuthError("resource metadata URL is not the MCP server's origin", cause: .serverSetup))
            }
        }
        let candidates = hinted.map { [$0] } ?? MCPOAuth.protectedResourceMetadataURLs(for: server)
        for url in candidates {
            if hinted == nil, let problem = MCPRemoteServer.endpointProblem(url) {
                return .failure(MCPOAuthError("resource metadata URL \(problem)", cause: .serverSetup))
            }
            guard let response = http(MCPOAuth.jsonRequest(url)), response.status == 200,
                let json = try? JSONValue.parse(response.body), let issuers = json["authorization_servers"]?.stringArray,
                let first = issuers.first, let issuer = URL(string: first)
            else { continue }
            guard let resource = json["resource"]?.stringValue else {
                return .failure(MCPOAuthError("resource metadata does not name this MCP server", cause: .serverSetup))
            }
            guard let resourceURL = URL(string: resource) else {
                return .failure(MCPOAuthError("resource metadata names a resource that is not this MCP URL (\(MCPOAuth.safeCode(resource)))", cause: .serverSetup))
            }
            guard MCPHTTPExchange.sameOrigin(resourceURL, server) else {
                return .failure(MCPOAuthError("resource metadata names a resource on another origin (\(MCPOAuth.safeCode(resource)))", cause: .serverSetup))
            }
            guard MCPOAuth.sameResource(resourceURL, server) else {
                return .failure(MCPOAuthError("resource metadata names a different URL than this MCP server (\(MCPOAuth.safeCode(resource)))", cause: .serverSetup))
            }
            if let problem = Self.endpointBindingProblem(issuer, issuer: issuer, server: server) {
                return .failure(MCPOAuthError("authorization server \(problem)", cause: .serverSetup))
            }
            return .success((server.absoluteString, issuer, json["scopes_supported"]?.stringArray?.joined(separator: " ")))
        }
        return .failure(MCPOAuthError("no protected resource metadata found"))
    }

    func authorizationServer(_ issuer: URL, server: URL) -> Result<ServerMetadata, MCPOAuthError> {
        if let problem = Self.endpointBindingProblem(issuer, issuer: issuer, server: server) {
            return .failure(MCPOAuthError("authorization server \(problem)", cause: .serverSetup))
        }
        for url in MCPOAuth.authorizationServerMetadataURLs(issuer: issuer) {
            guard let response = http(MCPOAuth.jsonRequest(url)), response.status == 200,
                let json = try? JSONValue.parse(response.body)
            else { continue }
            guard let authorize = json["authorization_endpoint"]?.stringValue.flatMap(URL.init(string:)),
                let token = json["token_endpoint"]?.stringValue.flatMap(URL.init(string:))
            else { return .failure(MCPOAuthError("authorization server metadata lacks its endpoints", cause: .serverSetup)) }
            let registration = json["registration_endpoint"]?.stringValue.flatMap(URL.init(string:))
            for (label, endpoint) in [("authorization", authorize), ("token", token)] + (registration.map { [("registration", $0)] } ?? []) {
                if let problem = MCPRemoteServer.endpointProblem(endpoint) {
                    return .failure(MCPOAuthError("\(label) endpoint \(problem)", cause: .serverSetup))
                }
            }
            guard json["code_challenge_methods_supported"]?.stringArray?.contains("S256") == true else {
                return .failure(MCPOAuthError("the authorization server does not offer PKCE S256; rv will not sign in without it", cause: .serverSetup))
            }
            guard let declared = json["issuer"]?.stringValue.flatMap(URL.init(string:)),
                Self.sameIdentifier(declared, issuer)
            else {
                return .failure(MCPOAuthError(
                    "authorization server metadata issuer does not match \(issuer.absoluteString)", cause: .serverSetup))
            }
            if let problem = Self.endpointsProblem(
                authorize: authorize, token: token, registration: registration, issuer: issuer, server: server)
            {
                return .failure(problem)
            }
            return .success(ServerMetadata(
                issuer: json["issuer"]?.stringValue ?? "",
                sendsIssuer: json["authorization_response_iss_parameter_supported"]?.boolValue == true,
                authorizationEndpoint: authorize, tokenEndpoint: token, registrationEndpoint: registration))
        }
        return .failure(MCPOAuthError("no authorization server metadata at \(issuer.absoluteString)"))
    }

    /// The discovery URL and the metadata `issuer` name the same identifier.
    static func sameIdentifier(_ lhs: URL, _ rhs: URL) -> Bool {
        MCPHTTPExchange.sameOrigin(lhs, rhs) && MCPOAuth.trimmedPath(lhs) == MCPOAuth.trimmedPath(rhs)
    }

    /// `endpointProblem`, plus the endpoint's origin is the issuer's, and
    /// loopback HTTP only when the MCP server itself is loopback.
    static func endpointBindingProblem(_ endpoint: URL, issuer: URL, server: URL) -> String? {
        if let problem = MCPRemoteServer.endpointProblem(endpoint) { return problem }
        guard MCPHTTPExchange.sameOrigin(endpoint, issuer) else {
            return "is not on the authorization server's origin"
        }
        let endpointIsLoopback = endpoint.host.map(MCPRemoteServer.isLoopback) ?? false
        let serverIsLoopback = server.host.map(MCPRemoteServer.isLoopback) ?? false
        if endpointIsLoopback, serverIsLoopback == false {
            return "is loopback but the MCP server is not"
        }
        return nil
    }

    /// Where a sign-in may go. The issuer may keep its endpoints on another
    /// host (RevenueCat: `mcp.revenuecat.ai` signs in on
    /// `api.revenuecat.com`), as RFC 8414 allows: the server could name that
    /// host as its authorization server outright. What stays refused is a
    /// split: the page a person signs in on and the endpoint that gets the
    /// code (and rv's PKCE verifier) must share an origin, or a server could
    /// show a real provider's page and collect the sign-in itself.
    static func endpointsProblem(
        authorize: URL, token: URL, registration: URL?, issuer: URL, server: URL
    ) -> MCPOAuthError? {
        let endpoints = [("authorization", authorize), ("token", token)] + (registration.map { [("registration", $0)] } ?? [])
        for (label, endpoint) in endpoints {
            // Each against its own origin: the https and loopback rules alone.
            if let problem = endpointBindingProblem(endpoint, issuer: endpoint, server: server) {
                return MCPOAuthError("\(label) endpoint \(problem)", cause: .serverSetup)
            }
        }
        let elsewhere = "is not on the authorization server's origin"
        guard MCPHTTPExchange.sameOrigin(authorize, token) else {
            let label = MCPHTTPExchange.sameOrigin(token, issuer) ? "authorization" : "token"
            return MCPOAuthError(
                "\(label) endpoint \(elsewhere)", cause: .splitSignIn(page: authorize.host ?? "", sentTo: token.host ?? ""))
        }
        if let registration, MCPHTTPExchange.sameOrigin(registration, issuer) == false,
            MCPHTTPExchange.sameOrigin(registration, authorize) == false
        {
            return MCPOAuthError("registration endpoint \(elsewhere)", cause: .serverSetup)
        }
        return nil
    }

    func register(_ endpoint: URL?, redirectURI: String) -> Result<(id: String, secret: String?), MCPOAuthError> {
        guard let endpoint else {
            return .failure(MCPOAuthError("the authorization server has no client registration; pass --client-id", cause: .needsClientID))
        }
        let body = JSONValue.object([
            "client_name": .string("rv"), "redirect_uris": .array([.string(redirectURI)]),
            "grant_types": .array([.string("authorization_code"), .string("refresh_token")]),
            "response_types": .array([.string("code")]), "token_endpoint_auth_method": .string("none"),
        ])
        let response = http(MCPOAuth.jsonRequest(endpoint, method: "POST", body: body))
        guard let response, response.status == 200 || response.status == 201, let json = try? JSONValue.parse(response.body),
            let id = json["client_id"]?.stringValue, id.isEmpty == false
        else {
            // A 4xx is a no to rv itself: some register only apps they approved.
            let refused = response.map { (400..<500).contains($0.status) && $0.status != 429 } ?? false
            return .failure(MCPOAuthError("client registration failed", cause: refused ? .needsClientID : .tryAgain))
        }
        return .success((id, json["client_secret"]?.stringValue))
    }
}

/// One-shot HTTP listener on 127.0.0.1 for the OAuth redirect.
struct MCPLoopbackRedirect: ~Copyable {
    let fd: Int32
    let port: Int

    private init(fd: Int32, port: Int) {
        self.fd = fd
        self.port = port
    }

    deinit { close(fd) }

    static func open() -> MCPLoopbackRedirect? {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard bound == 0, listen(fd, 8) == 0, named == 0 else {
            close(fd)
            return nil
        }
        return MCPLoopbackRedirect(fd: fd, port: Int(UInt16(bigEndian: actual.sin_port)))
    }

    /// Query parameters of the `GET /callback` whose state matches; other
    /// requests get 404 and a state mismatch gets 400, and waiting
    /// continues — any local process can knock on the port, so the first
    /// knock must neither consume the sign-in nor leak its descriptor(s).
    func wait(timeout: TimeInterval, state expectedState: String) -> [String: String]? {
        let deadline = Date().addingTimeInterval(timeout)
        var attempts = 0
        while Date() < deadline, attempts < 32 {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = Int32(max(1, min(1000, deadline.timeIntervalSinceNow * 1000)))
            guard poll(&poller, 1, remaining) > 0 else { continue }
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { continue }
            attempts += 1
            let parameters = Self.callbackParameters(connection)
            guard let parameters else {
                Self.respond(connection, status: "404 Not Found", text: "Not found")
                close(connection)
                continue
            }
            guard parameters["state"] == expectedState else {
                Self.respond(connection, status: "400 Bad Request", text: "That sign-in link does not match this rv sign-in.")
                close(connection)
                // A knock carrying a code or an error is the browser flow
                // itself, gone wrong: fail fast. A bare knock (a port scan,
                // a stray tab) must not consume the attempt — keep waiting.
                if parameters["code"] != nil || parameters["error"] != nil { return parameters }
                continue
            }
            let failed = parameters["error"] != nil
            Self.respond(
                connection, status: "200 OK",
                text: failed ? "The sign-in was refused. You can close this window." : "rv is signed in. You can close this window.")
            close(connection)
            return parameters
        }
        return nil
    }

    private static func callbackParameters(_ connection: Int32) -> [String: String]? {
        guard let target = requestTarget(connection), let components = URLComponents(string: target),
            components.path == "/callback"
        else { return nil }
        var parameters: [String: String] = [:]
        for item in components.queryItems ?? [] where parameters[item.name] == nil { parameters[item.name] = item.value ?? "" }
        return parameters
    }

    /// The target of a `GET` request line, read within 5 seconds and 8 KiB.
    static func requestTarget(_ connection: Int32) -> String? {
        var bytes: [UInt8] = []
        let deadline = Date().addingTimeInterval(5)
        while bytes.count < 8192, bytes.firstIndex(of: 0x0A) == nil, Date() < deadline {
            var poller = pollfd(fd: connection, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 200) > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 2048)
            let n = read(connection, &chunk, chunk.count)
            guard n > 0 else { break }
            bytes += chunk[0..<n]
        }
        guard let end = bytes.firstIndex(of: 0x0A) else { return nil }
        let parts = String(decoding: bytes[..<end], as: UTF8.self).split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return nil }
        return String(parts[1])
    }

    static func respond(_ connection: Int32, status: String, text: String) {
        let body = Array("<!doctype html><title>rv</title><p>\(text)</p>\n".utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let bytes = Array(head.utf8) + body
        // send with MSG_NOSIGNAL: any local process can reach this port and
        // reset before its answer, which a plain write turns into SIGPIPE.
        _ = bytes.withUnsafeBytes { send(connection, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    }
}

/// Where `rv mcp connect` keeps tokens: the login Keychain on macOS
/// (`rv.mcp.oauth`, account = server name), an owner-only file per server
/// under `mcp-oauth/` in the rv config directory elsewhere.
public struct MCPOAuthTokenStore: Sendable {
    public static let keychainService = OwnedKeychainItem.mcpOAuthService
    public static let directoryName = "mcp-oauth"

    public var load: @Sendable (String) -> MCPOAuthTokens?
    /// Whether anything is stored, told without reading it: a look at a
    /// screen never opens the Keychain's own sheet.
    public var holds: @Sendable (String) -> Bool
    public var save: @Sendable (String, MCPOAuthTokens) -> Bool
    /// True when nothing is stored afterwards.
    public var remove: @Sendable (String) -> Bool
    /// Runs `body` holding the per-server interprocess lock, so two
    /// `rv mcp serve` processes cannot refresh one rotating token at the
    /// same time (the second refresh reads as token reuse and the family
    /// is revoked). False when the lock could not be taken in time.
    public var withExclusiveLock: @Sendable (String, @Sendable () -> Void) -> Bool

    public init(
        load: @escaping @Sendable (String) -> MCPOAuthTokens?, save: @escaping @Sendable (String, MCPOAuthTokens) -> Bool,
        remove: @escaping @Sendable (String) -> Bool, holds: (@Sendable (String) -> Bool)? = nil,
        withExclusiveLock: @escaping @Sendable (String, @Sendable () -> Void) -> Bool = { _, body in body(); return true }
    ) {
        self.load = load
        self.holds = holds ?? { load($0) != nil }
        self.save = save
        self.remove = remove
        self.withExclusiveLock = withExclusiveLock
    }

    /// flock on `mcp-oauth/.<server>.lock`, bounded past the refresh HTTP
    /// timeout so a peer mid-refresh is waited out, not raced.
    static func interprocessLock(configDirectory: URL) -> @Sendable (String, @Sendable () -> Void) -> Bool {
        { server, body in
            let directory = configDirectory.appendingPathComponent(directoryName, isDirectory: true)
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(directory.appendingPathComponent(".\(server).lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            for attempt in 0..<400 {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    body()
                    _ = flock(fd, LOCK_UN)
                    return true
                }
                if errno != EWOULDBLOCK && errno != EINTR { return false }
                if attempt < 399 { usleep(100_000) }
            }
            return false
        }
    }

    public static let none = MCPOAuthTokenStore(load: { _ in nil }, save: { _, _ in false }, remove: { _ in true })

    public static func live(configDirectory: URL) -> MCPOAuthTokenStore {
        #if os(macOS)
        let writer = SecretKeychainWriter.live
        return MCPOAuthTokenStore(
            load: { server in
                guard let value = OwnedKeychain.read(.mcpOAuthTokens(server: server)) else { return nil }
                return MCPOAuthTokens.decode(Data(value.revealed()))
            },
            save: { server, tokens in writer.store(keychainService, server, tokens.encoded()) },
            remove: { server in writer.delete(keychainService, server) },
            holds: { server in
                SecretResolver.live(environment: [:], home: "").version(.keychain(service: keychainService, account: server)) != nil
            },
            withExclusiveLock: interprocessLock(configDirectory: configDirectory))
        #else
        return file(configDirectory: configDirectory)
        #endif
    }

    public static func file(configDirectory: URL) -> MCPOAuthTokenStore {
        let directory = configDirectory.appendingPathComponent(directoryName, isDirectory: true)
        @Sendable func url(_ server: String) -> URL { directory.appendingPathComponent("\(server).json", isDirectory: false) }
        return MCPOAuthTokenStore(
            load: { server in
                guard case .success(let data?) = OwnerOnlyFile.read(url(server), maximumBytes: 256 * 1024, confidential: true) else { return nil }
                return MCPOAuthTokens.decode(data)
            },
            save: { server, tokens in
                try? FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return OwnerOnlyFile.write(tokens.encoded(), to: url(server))
            },
            remove: { server in unlink(url(server).path) == 0 || errno == ENOENT },
            withExclusiveLock: interprocessLock(configDirectory: configDirectory))
    }
}

extension MCPRemoteAuthorizer {
    /// Serves the stored token, refreshes it when it is about to expire or
    /// after a 401, saves the result, and reports each new token so the
    /// gateway can scrub it.
    public static func oauth(
        server: String, tokens: MCPOAuthTokens, store: MCPOAuthTokenStore, http: @escaping MCPHTTPClient = MCPOAuthHTTP.live,
        clock: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void,
        refreshed: @escaping @Sendable (MCPOAuthTokens) -> Void
    ) -> MCPRemoteAuthorizer {
        let current = Mutex(tokens)
        let gate = Mutex(0)
        let refresh: @Sendable (String?) -> Bool = { rejected in
            gate.withLock { _ in
                // Under the interprocess lock: reload first, since a peer
                // process may already have rotated the token; refreshing the
                // spent one would read as reuse and revoke the family.
                let outcome = Mutex(false)
                let locked = store.withExclusiveLock(server) {
                    var held = current.withLock { $0 }
                    if let stored = store.load(server), stored.accessToken != held.accessToken {
                        held = stored
                        current.withLock { $0 = stored }
                        refreshed(stored)
                    }
                    if let rejected, held.accessToken != rejected {
                        outcome.withLock { $0 = true }
                        return
                    }
                    switch MCPOAuth.refresh(held, http: http, now: clock()) {
                    case .failure(let error):
                        log("MCP server \(server): could not refresh its OAuth token: \(error.message)")
                    case .success(let next):
                        current.withLock { $0 = next }
                        if store.save(server, next) == false { log("MCP server \(server): could not save its refreshed OAuth token") }
                        refreshed(next)
                        outcome.withLock { $0 = true }
                    }
                }
                if locked == false {
                    log("MCP server \(server): another rv process is refreshing its OAuth token; not racing it")
                }
                return outcome.withLock { $0 }
            }
        }
        return MCPRemoteAuthorizer(
            token: {
                let (token, stale) = current.withLock { ($0.accessToken, $0.expiresSoon(clock()) && $0.refreshToken != nil) }
                if stale { _ = refresh(token) }
                return current.withLock { $0.accessToken }
            },
            refresh: refresh)
    }
}
