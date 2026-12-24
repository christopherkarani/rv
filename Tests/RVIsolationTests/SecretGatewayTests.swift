#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVIsolationCore
@testable import RVSecrets

/// Upstream stand-in: records what the gateway forwarded and answers with a
/// canned response delivered in the given chunks.
final class RecordingUpstream: Sendable {
    struct Seen: Sendable {
        var method: String
        var url: String
        var headers: [String: String]
        var body: Data
    }

    let seen = Mutex<[Seen]>([])
    let status: Int
    let headers: [(name: String, value: String)]
    let chunks: [Data]
    /// Answers with the received Authorization header in a header and the body, like a debug route.
    let echoesAuthorization: Bool

    init(
        status: Int = 200, headers: [(name: String, value: String)] = [], chunks: [Data] = [],
        echoesAuthorization: Bool = false
    ) {
        self.echoesAuthorization = echoesAuthorization
        self.status = status
        self.headers = headers
        self.chunks = chunks
    }

    var transport: SecretUpstreamTransport {
        SecretUpstreamTransport { request, sink in
            var headers: [String: String] = [:]
            for header in request.headers { headers[header.name.lowercased()] = header.value }
            self.seen.withLock {
                $0.append(Seen(
                    method: request.method, url: request.url.absoluteString, headers: headers, body: request.body))
            }
            let echo = self.echoesAuthorization ? headers["authorization"] ?? "" : nil
            sink.head(status: self.status, headers: self.headers + (echo.map { [("X-Echo", $0)] } ?? []))
            if let echo { _ = sink.body(Data(echo.utf8)) }
            for chunk in self.chunks where sink.body(chunk) == false { break }
            sink.finish()
        }
    }

    var requests: [Seen] { seen.withLock { $0 } }
}

struct GatewayExchange {
    var status: Int
    var headers: [String: String]
    var body: String
}

/// One raw HTTP/1.1 exchange against 127.0.0.1:`port`; reads to EOF.
func gatewayExchange(port: Int, _ request: String) throws -> GatewayExchange {
    #if canImport(Darwin)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    try #require(fd >= 0)
    defer { close(fd) }
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    #if canImport(Darwin)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    try #require(connected == 0)
    let bytes = Array(request.utf8)
    var written = 0
    while written < bytes.count {
        let n = bytes.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return write(fd, base + written, raw.count - written)
        }
        try #require(n > 0)
        written += n
    }
    var response: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 8192)
    while true {
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n <= 0 { break }
        response += buffer.prefix(n)
    }
    let text = String(decoding: response, as: UTF8.self)
    var parts = text.components(separatedBy: "\r\n\r\n")
    // A 100 Continue interim response precedes the real head.
    while let first = parts.first, first.hasPrefix("HTTP/1.1 100") { parts.removeFirst() }
    let headLines = (parts.first ?? "").components(separatedBy: "\r\n")
    let status = Int(headLines.first?.split(separator: " ").dropFirst().first ?? "") ?? -1
    var headers: [String: String] = [:]
    for line in headLines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    var body = parts.dropFirst().joined(separator: "\r\n\r\n")
    if headers["transfer-encoding"] == "chunked" { body = dechunk(body) }
    return GatewayExchange(status: status, headers: headers, body: body)
}

private func dechunk(_ text: String) -> String {
    var bytes = Array(text.utf8)[...]
    var output: [UInt8] = []
    while let lineEnd = bytes.firstIndex(of: 13) {
        let size = Int(String(decoding: bytes[bytes.startIndex..<lineEnd], as: UTF8.self), radix: 16) ?? 0
        bytes = bytes[(lineEnd + 2)...]
        if size == 0 { break }
        output += bytes.prefix(size)
        bytes = bytes.dropFirst(size + 2)
    }
    return String(decoding: output, as: UTF8.self)
}

final class AuditRecords: Sendable {
    let items = Mutex<[SecretUseRecord]>([])
    /// What the audit sink reports back; false stands for a failed append.
    let accepting: Bool

    init(accepting: Bool = true) {
        self.accepting = accepting
    }

    func record(_ record: SecretUseRecord) -> Bool {
        items.withLock { $0.append(record) }
        return accepting
    }
}

@Suite("SecretGateway")
struct SecretGatewayTests {
    private func harness(
        upstream: RecordingUpstream, value: String = "sk-live-REAL-0123456789", prefix: String = "sk-",
        surfaces: Set<GatewaySurface> = [.header], rules: [GatewayAccessRule] = [], audit: AuditRecords
    ) throws -> (SecretGateway, Int, SecretPlaceholder) {
        let gateway = SecretGateway(transport: upstream.transport, peers: .fixed(.member), audit: audit.record)
        let port = try gateway.start().get()
        let placeholder = SecretPlaceholder.mint(prefix: prefix)
        gateway.register(placeholder, entry: SecretGateway.Entry(
            secret: "OPENAI_API_KEY", prefix: prefix, value: try #require(SecretValue(value)),
            upstream: try #require(URL(string: "https://api.example.com/v1")), fingerprint: "abcd", runtime: "R1",
            surfaces: surfaces, rules: rules, processGroup: testProcessGroup))
        return (gateway, port, placeholder)
    }

    @Test func forwardsTheRealValueOnlyUpstreamAndScrubsTheEcho() throws {
        let secret = "sk-live-REAL-0123456789"
        let upstream = RecordingUpstream(
            status: 200,
            headers: [("Content-Type", "application/json"), ("X-Echo", "key=\(secret)"), ("Content-Length", "99")],
            chunks: [Data("{\"auth\":\"Bearer sk-live-RE".utf8), Data("AL-0123456789\",\"ok\":true}".utf8)])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }

        let response = try gatewayExchange(port: port,
            "POST /s/OPENAI_API_KEY/chat/completions?stream=false HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "Authorization: Bearer \(placeholder.text)\r\nContent-Type: application/json\r\n"
                + "Accept-Encoding: gzip\r\nContent-Length: 11\r\n\r\n{\"a\":\"b\"}\r\n")

        let seen = try #require(upstream.requests.first)
        #expect(seen.method == "POST")
        #expect(seen.url == "https://api.example.com/v1/chat/completions?stream=false")
        #expect(seen.headers["authorization"] == "Bearer \(secret)")
        #expect(seen.headers["accept-encoding"] == "identity")
        #expect(seen.headers["host"] == nil)
        #expect(seen.body == Data("{\"a\":\"b\"}\r\n".utf8))

        #expect(response.status == 200)
        #expect(response.body == "{\"auth\":\"Bearer \(placeholder.text)\",\"ok\":true}")
        #expect(response.headers["x-echo"] == "key=\(placeholder.text)")
        #expect(response.headers["content-length"] == nil)
        #expect(response.body.contains(secret) == false)

        let record = try #require(audit.items.withLock { $0.last })
        #expect(record.allowed)
        #expect(record.secret == "OPENAI_API_KEY")
        #expect(record.runtime == "R1")
        #expect(record.path == "/s/OPENAI_API_KEY/chat/completions")
        #expect(record.upstreamHost == "api.example.com")
        #expect(record.status == 200)
        #expect(record.fingerprint == "abcd")
    }

    @Test func refusesUnknownAndRevokedPlaceholdersWithoutCallingUpstream() throws {
        let upstream = RecordingUpstream()
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }

        let stranger = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(SecretPlaceholder.mint(prefix: "sk-").text)\r\n\r\n")
        #expect(stranger.status == 403)
        let bare = try gatewayExchange(port: port, "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer sk-x\r\n\r\n")
        #expect(bare.status == 401)
        let unrouted = try gatewayExchange(port: port, "GET /v1/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(unrouted.status == 404)

        gateway.revoke([placeholder])
        let revoked = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(revoked.status == 403)
        #expect(upstream.requests.isEmpty)
        #expect(audit.items.withLock { $0.allSatisfy { $0.allowed == false } && $0.count == 4 })
    }

    @Test func secretValuesCannotReshapeTheUpstreamRequest() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(
            upstream: upstream, value: "x?admin=1&/../admin\r\nX-Injected: yes", prefix: "",
            surfaces: Set(GatewaySurface.allCases), audit: audit)
        defer { gateway.stop() }

        let query = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models?key=\(placeholder.text) HTTP/1.1\r\n\r\n")
        #expect(query.status == 200)
        let seen = try #require(upstream.requests.first)
        #expect(seen.url == "https://api.example.com/v1/models?key=x%3Fadmin%3D1%26%2F..%2Fadmin%0D%0AX-Injected%3A%20yes")
        #expect(seen.headers["x-injected"] == nil)

        let path = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/bot\(placeholder.text)/send HTTP/1.1\r\n\r\n")
        #expect(path.status == 400)
        let header = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(header.status == 400)
        #expect(header.body.contains("x?admin") == false)
        #expect(upstream.requests.count == 1)
    }

    @Test func placeholdersOffTheirSurfacesOrRepeatedNeverReachUpstream() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let query = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models?key=\(placeholder.text) HTTP/1.1\r\n\r\n")
        #expect(query.status == 403)
        #expect(query.body.contains("not allowed"))
        let twice = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "X-Debug: \(placeholder.text)\r\n\r\n")
        #expect(twice.status == 403)
        #expect(upstream.requests.isEmpty)
        #expect(audit.items.withLock { $0.count == 2 && $0.allSatisfy { $0.allowed == false } })
        let header = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(header.status == 200)
    }

    @Test func requestsOutsideAllowRulesAreRefusedBeforeTheBodyIsRead() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(
            upstream: upstream, prefix: "", surfaces: [.header, .path], rules: GatewayAccessPreset.readOnly.rules,
            audit: audit)
        defer { gateway.stop() }
        // Content-Length promises a body that never arrives: a refusal that
        // waited for it would hit the 30 s read timeout instead.
        let started = Date()
        let delete = try gatewayExchange(port: port,
            "DELETE /s/OPENAI_API_KEY/bot\(placeholder.text)/repo HTTP/1.1\r\nContent-Length: 100\r\n\r\n")
        #expect(delete.status == 403)
        #expect(Date().timeIntervalSince(started) < 10)
        let traversal = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/a/%2e%2e/admin HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(traversal.status == 400)
        #expect(upstream.requests.isEmpty)
        let records = audit.items.withLock { $0 }
        #expect(records.count == 2 && records.allSatisfy { $0.allowed == false })
        #expect(records.first?.method == "DELETE")
        #expect(records.first?.path == "/s/OPENAI_API_KEY/botrvph_[redacted]/repo")
        #expect(records.first?.reason == GatewayRefusal.outsideAllowRules.reason)
        let read = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(read.status == 200)
    }

    @Test func echoMethodsAreRefusedBeforeTheCredentialIsInjected() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        for method in ["TRACE", "TRACK"] {
            let response = try gatewayExchange(port: port,
                "\(method) /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
            #expect(response.status == 405, "\(method)")
        }
        #expect(upstream.requests.isEmpty)
        #expect(audit.items.withLock { $0.count == 2 && $0.allSatisfy { $0.allowed == false } })
    }

    @Test func hopByHopAndMethodOverrideHeadersAreStrippedAndHostIsPinned() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "POST /s/OPENAI_API_KEY/models HTTP/1.1\r\nHost: evil.example\r\n"
                + "Authorization: Bearer \(placeholder.text)\r\nConnection: keep-alive, X-Hop\r\nX-Hop: 1\r\n"
                + "Keep-Alive: timeout=5\r\nProxy-Foo: x\r\nTE: trailers\r\nTrailer: X-T\r\nUpgrade: h2c\r\n"
                + "X-HTTP-Method-Override: DELETE\r\nX-HTTP-Method: DELETE\r\nX-Method-Override: DELETE\r\n"
                + "X-Kept: yes\r\nContent-Length: 0\r\n\r\n")
        #expect(response.status == 200)
        let seen = try #require(upstream.requests.first)
        #expect(seen.method == "POST")
        #expect(URL(string: seen.url)?.host == "api.example.com")
        #expect(Set(seen.headers.keys) == ["authorization", "x-kept", "accept-encoding"])
        #expect(seen.headers["authorization"] == "Bearer sk-live-REAL-0123456789")
    }

    @Test func placeholdersInStrippedHeadersAreNeverSubstituted() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        for headers in [
            "Connection: X-Smuggle\r\nX-Smuggle: Bearer \(placeholder.text)",
            "Proxy-Authorization: Bearer \(placeholder.text)",
            "Connection: Authorization\r\nAuthorization: Bearer \(placeholder.text)",
        ] {
            let response = try gatewayExchange(port: port, "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\n\(headers)\r\n\r\n")
            #expect(response.status == 401, "\(headers)")
        }
        #expect(upstream.requests.isEmpty)
    }

    @Test func upstreamRejectionOfTheBrokeredCredentialBecomesA502WithoutAChallenge() throws {
        let upstream = RecordingUpstream(
            status: 401, headers: [("WWW-Authenticate", "Bearer realm=\"api\""), ("Content-Type", "application/json")],
            chunks: [Data("{\"error\":\"invalid_api_key\"}".utf8)])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(response.status == 502)
        #expect(response.headers["www-authenticate"] == nil)
        #expect(response.body.contains("brokered credential was rejected"))
        #expect(response.body.contains("invalid_api_key") == false)
        let record = try #require(audit.items.withLock { $0.last })
        #expect(record.status == 502)
        #expect(record.upstreamStatus == 401)
        #expect(record.activity == .brokered)
        #expect(record.reason?.contains("401") == true)
    }

    @Test func aFailedAuditAppendRefusesTheRequestBeforeItIsForwarded() throws {
        let upstream = RecordingUpstream(status: 200, chunks: [Data("ok".utf8)])
        let audit = AuditRecords(accepting: false)
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(response.status == 503)
        #expect(response.body.contains("audit log"))
        #expect(upstream.requests.isEmpty)
        let records = audit.items.withLock { $0 }
        #expect(records.map(\.stage) == [.forward, .complete])
        #expect(records.last?.activity == .refused)
        #expect(records.last?.refusal?.code == "auditUnavailable")
        #expect(records.last?.status == 503)
    }

    @Test func activityRecordsNameSecretSurfacesStatusAndDurationButNoValue() throws {
        let upstream = RecordingUpstream(status: 201, chunks: [Data("ok".utf8)])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, surfaces: [.header, .query], audit: audit)
        defer { gateway.stop() }
        _ = try gatewayExchange(port: port,
            "POST /s/OPENAI_API_KEY/chat?key=\(placeholder.text)&q=private HTTP/1.1\r\n"
                + "Authorization: Bearer \(placeholder.text)\r\nContent-Length: 0\r\n\r\n")
        let records = audit.items.withLock { $0 }
        #expect(records.map(\.stage) == [.forward, .complete])
        #expect(records.allSatisfy { $0.activity == .brokered && $0.secret == "OPENAI_API_KEY" })
        #expect(records[0].upstreamStatus == nil)
        let done = try #require(records.last)
        #expect(done.surfaces == ["header", "query"])
        #expect(done.method == "POST")
        #expect(done.path == "/s/OPENAI_API_KEY/chat")
        #expect(done.upstreamStatus == 201)
        #expect(done.status == 201)
        #expect(done.durationMilliseconds >= 0)
        #expect(done.allowed)
        for record in records {
            let text = String(describing: record)
            #expect(text.contains(placeholder.token) == false)
            #expect(text.contains("sk-live-REAL") == false)
            #expect(text.contains("private") == false)
        }
    }

    @Test func misuseRefusalsForASecretWithNoLivePlaceholderAreRefusedNotBlocked() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, _) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let fake = String(repeating: "ab", count: SecretPlaceholder.tokenLength / 2)
        _ = try gatewayExchange(port: port, "TRACE /s/PROD_DB_PASSWORD/x HTTP/1.1\r\n\r\n")
        _ = try gatewayExchange(port: port, "GET /s/AWS_SECRET/rvph%5F\(fake) HTTP/1.1\r\n\r\n")
        _ = try gatewayExchange(port: port, "TRACE /s/OPENAI_API_KEY/x HTTP/1.1\r\n\r\n")
        let records = audit.items.withLock { $0 }
        #expect(records.map(\.refusal?.code) == ["echoMethod", "encodedPlaceholder", "echoMethod"])
        #expect(records.map(\.activity) == [.refused, .refused, .blocked])
    }

    /// The client reacts to a refusal at once, and `rv run` then stops the
    /// gateway, dropping every placeholder. The misuse finding must already
    /// be decided and recorded by the time the response leaves.
    @Test func aMisuseRefusalIsRecordedAsBlockedEvenIfThePlaceholderGoesOnceTheResponseIsSent() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let gateway = SecretGateway(transport: upstream.transport, peers: .fixed(.member), audit: audit.record)
        let placeholder = SecretPlaceholder.mint(prefix: "sk-")
        gateway.register(placeholder, entry: SecretGateway.Entry(
            secret: "OPENAI_API_KEY", prefix: "sk-", value: try #require(SecretValue("sk-live-REAL-0123456789")),
            upstream: try #require(URL(string: "https://api.example.com/v1")), fingerprint: "abcd", runtime: "R1",
            surfaces: [.header], rules: [], processGroup: testProcessGroup))
        // What teardown does to the placeholder once the client has its answer.
        gateway.afterRefusalSent = { [unowned gateway] in gateway.revoke([placeholder]) }
        let port = try gateway.start().get()
        defer { gateway.stop() }

        let response = try gatewayExchange(port: port, "TRACE /s/OPENAI_API_KEY/x HTTP/1.1\r\n\r\n")
        // An echo method is refused as 405 Method Not Allowed.
        #expect(response.status == 405)
        #expect(gateway.liveCount == 0)
        let records = audit.items.withLock { $0 }
        #expect(records.map(\.refusal?.code) == ["echoMethod"])
        #expect(records.map(\.activity) == [.blocked])
    }

    @Test func policyRefusalsAreBlockedOtherRefusalsRefusedAndFailedExchangesErrors() throws {
        let upstream = RecordingUpstream(status: 200, chunks: [Data("ok".utf8)])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        _ = try gatewayExchange(port: port, "GET /s/OPENAI_API_KEY/m?k=\(placeholder.text) HTTP/1.1\r\n\r\n")
        _ = try gatewayExchange(port: port, "GET /s/OPENAI_API_KEY/m HTTP/1.1\r\n\r\n")
        let records = audit.items.withLock { $0 }
        #expect(records.map(\.activity) == [.blocked, .refused])
        #expect(records.map(\.refusal?.code) == ["surfaceNotAllowed", "noPlaceholder"])
        #expect(records.allSatisfy { $0.allowed == false && $0.stage == .complete })

        let failing = AuditRecords()
        let broken = SecretGateway(transport: SecretUpstreamTransport { _, sink in sink.fail("connection reset") },
            peers: .fixed(.member), audit: failing.record)
        defer { broken.stop() }
        let brokenPort = try broken.start().get()
        broken.register(placeholder, entry: SecretGateway.Entry(
            secret: "OPENAI_API_KEY", prefix: "sk-", value: try #require(SecretValue("sk-live-REAL-0123456789")),
            upstream: try #require(URL(string: "https://api.example.com")), fingerprint: nil, runtime: nil,
            processGroup: testProcessGroup))
        let response = try gatewayExchange(port: brokenPort,
            "GET /s/OPENAI_API_KEY/m HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(response.status == 502)
        let failed = try #require(failing.items.withLock { $0.last })
        #expect(failed.activity == .error)
        #expect(failed.upstreamStatus == nil)
        #expect(failed.reason == "connection reset")
    }

    @Test func compressedResponsesAreRefusedBecauseTheyCannotBeScanned() throws {
        let gzipped = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        for coding in ["gzip", "br", "deflate, gzip", "zstd"] {
            let upstream = RecordingUpstream(
                status: 200, headers: [("Content-Encoding", coding), ("Content-Type", "application/json")],
                chunks: [gzipped])
            let audit = AuditRecords()
            let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
            defer { gateway.stop() }
            let response = try gatewayExchange(port: port,
                "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
            #expect(upstream.requests.first?.headers["accept-encoding"] == "identity")
            #expect(response.status == 502, "\(coding)")
            #expect(response.body.contains("compressed"))
            #expect(response.body.utf8.contains(0x8b) == false)
            let record = try #require(audit.items.withLock { $0.last })
            #expect(record.status == 502)
            #expect(record.reason?.contains("compressed") == true)
        }
    }

    @Test func identityEncodedAndBodilessCompressedResponsesPass() throws {
        for (method, coding) in [("GET", "identity"), ("HEAD", "gzip")] {
            let upstream = RecordingUpstream(
                status: 200, headers: [("Content-Encoding", coding)], chunks: method == "GET" ? [Data("ok".utf8)] : [])
            let audit = AuditRecords()
            let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
            defer { gateway.stop() }
            let response = try gatewayExchange(port: port,
                "\(method) /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
            #expect(response.status == 200, "\(method) \(coding)")
        }
    }

    @Test func encodedEchoesOfTheValueAreScrubbedEndToEnd() throws {
        let secret = "sk-live-REAL-0123456789"
        let base64 = Data(secret.utf8).base64EncodedString()
        let upstream = RecordingUpstream(
            status: 200, headers: [("Content-Type", "application/json")],
            chunks: [Data("{\"b64\":\"\(base64.prefix(10))".utf8), Data("\(base64.dropFirst(10))\",\"pct\":\"sk%2Dlive".utf8),
                Data("-REAL-0123456789\"}".utf8)])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(response.status == 200)
        #expect(response.body == "{\"b64\":\"[rv:redacted]\",\"pct\":\"\(placeholder.text)\"}")
    }

    @Test func basicAuthTokensWorkAndEncodedPlaceholdersNeverLeaveTheGateway() throws {
        let upstream = RecordingUpstream(status: 200)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, prefix: "", audit: audit)
        defer { gateway.stop() }
        let credentials = Data("x-access-token:\(placeholder.text)".utf8).base64EncodedString()
        let clone = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/repo.git/info/refs?service=git-upload-pack HTTP/1.1\r\n"
                + "Authorization: Basic \(credentials)\r\n\r\n")
        #expect(clone.status == 200)
        let seen = try #require(upstream.requests.first)
        #expect(seen.headers["authorization"]
            == "Basic " + Data("x-access-token:sk-live-REAL-0123456789".utf8).base64EncodedString())

        let encoded = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models?key=rvph%5F\(placeholder.token) HTTP/1.1\r\n"
                + "Authorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(encoded.status == 400)
        #expect(upstream.requests.count == 1)
    }

    @Test func echoedBasicCredentialsAreScrubbedBackToThePlaceholder() throws {
        let secret = "sk-live-REAL-0123456789"
        let upstream = RecordingUpstream(status: 200, echoesAuthorization: true)
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, prefix: "", audit: audit)
        defer { gateway.stop() }
        let credentials = Data("x-access-token:\(placeholder.text)".utf8).base64EncodedString()
        let response = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/headers HTTP/1.1\r\nAuthorization: Basic \(credentials)\r\n\r\n")

        let real = Data("x-access-token:\(secret)".utf8).base64EncodedString()
        let seen = try #require(upstream.requests.first)
        #expect(seen.headers["authorization"] == "Basic \(real)")
        #expect(response.status == 200)
        #expect(response.headers["x-echo"] == "Basic \(credentials)")
        #expect(response.body == "Basic \(credentials)")
        #expect(response.headers["x-echo"]?.contains(real) == false)
        #expect(response.body.contains(real) == false)
    }

    @Test func base64FragmentsOfASecretMatchAtEveryAlignment() {
        let secret = Array("sk-live-REAL-0123456789".utf8)
        let fragments = GatewaySubstitution.base64Fragments(of: secret).map { String(decoding: $0, as: UTF8.self) }
        #expect(fragments.count == 3)
        for lead in 0..<3 {
            let encoded = Data((Array(repeating: UInt8(ascii: "u"), count: lead) + secret + Array("::tail".utf8)).map { $0 })
                .base64EncodedString()
            #expect(fragments.contains { encoded.contains($0) })
        }
    }

    @Test func upstreamChallengeOnANon401StatusIsPassedThroughWithoutTheChallenge() throws {
        let upstream = RecordingUpstream(
            status: 403,
            headers: [("WWW-Authenticate", "Bearer error=\"insufficient_scope\", scope=\"files.write\""),
                      ("Content-Type", "application/json")],
            chunks: [Data("{\"error\":\"insufficient_scope\"}".utf8)])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(response.status == 403)
        #expect(response.headers["www-authenticate"] == nil)
        #expect(response.body.contains("insufficient_scope"))
    }

    @Test func acceptsChunkedBodiesAndExpectContinue() throws {
        let upstream = RecordingUpstream(status: 201, chunks: [Data("created".utf8)])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "PUT /s/OPENAI_API_KEY/files HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Expect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n")
        #expect(response.status == 201)
        #expect(response.body == "created")
        #expect(upstream.requests.first?.body == Data("Wikipedia".utf8))
        #expect(upstream.requests.first?.headers["expect"] == nil)
    }

    @Test func headWithIllegalBodyFramingIsRefused() throws {
        let upstream = RecordingUpstream()
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let overflow = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Transfer-Encoding: chunked\r\n\r\n1\r\nA\r\n7fffffffffffffff\r\n")
        #expect(overflow.status == 413)
        let oversized = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Content-Length: \(SecretGateway.maximumBodyBytes + 1)\r\n\r\n")
        #expect(oversized.status == 413)
        let invalid = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Content-Length: nope\r\n\r\n")
        #expect(invalid.status == 413)
        let secondLength = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Content-Length: 0\r\nContent-Length: \(SecretGateway.maximumBodyBytes + 1)\r\n\r\n")
        #expect(secondLength.status == 413)
        let disagree = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Content-Length: 0\r\nContent-Length: 1\r\n\r\n")
        #expect(disagree.status == 413)
        let besideChunked = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Transfer-Encoding: chunked\r\nContent-Length: \(SecretGateway.maximumBodyBytes + 1)\r\n\r\n"
                + "0\r\n\r\n")
        #expect(besideChunked.status == 413)
        #expect(upstream.requests.isEmpty)
        #expect(audit.items.withLock { $0.allSatisfy { $0.allowed == false } && $0.isEmpty == false })
    }

    @Test func headResponsesCarryNoBodyFraming() throws {
        let upstream = RecordingUpstream(status: 200, headers: [("ETag", "x")])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(response.status == 200)
        #expect(response.headers["transfer-encoding"] == nil)
        #expect(response.body.isEmpty)
        let zero = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Content-Length: 0\r\n\r\n")
        #expect(zero.status == 200)
        #expect(zero.body.isEmpty)
        #expect(upstream.requests.count == 2)
    }

    /// SDKs size downloads from HEAD (S3 HeadObject's ContentLength), so a
    /// bodiless response keeps the upstream length; a body never does.
    @Test func headResponsesKeepTheUpstreamContentLength() throws {
        let upstream = RecordingUpstream(status: 200, headers: [("Content-Length", "1234")])
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "HEAD /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "1234")
        #expect(response.headers["transfer-encoding"] == nil)
        #expect(response.body.isEmpty)

        #expect(GatewayHeaders.bodilessContentLength([("Content-Length", "12")]) == "12")
        #expect(GatewayHeaders.bodilessContentLength([("Content-Length", "1"), ("content-length", "2")]) == nil)
        #expect(GatewayHeaders.bodilessContentLength([("Content-Length", "-1")]) == nil)
        #expect(GatewayHeaders.bodilessContentLength([("Content-Length", "1\r\nX: y")]) == nil)
        #expect(GatewayHeaders.bodilessContentLength([]) == nil)
    }

    @Test func oversizedBodiesAreRefused() throws {
        let upstream = RecordingUpstream()
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "POST /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Content-Length: \(SecretGateway.maximumBodyBytes + 1)\r\n\r\n")
        #expect(response.status == 413)
        #expect(upstream.requests.isEmpty)
    }

    @Test func chunkedSizeThatOverflowsTheTotalIsRefusedAndTheGatewayStaysUp() throws {
        #expect(Int("7fffffffffffffff", radix: 16) == Int.max)
        let upstream = RecordingUpstream()
        let audit = AuditRecords()
        let (gateway, port, placeholder) = try harness(upstream: upstream, audit: audit)
        defer { gateway.stop() }
        let response = try gatewayExchange(port: port,
            "POST /s/OPENAI_API_KEY/x HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n"
                + "Transfer-Encoding: chunked\r\n\r\n1\r\nA\r\n7fffffffffffffff\r\n")
        #expect(response.status == 413)
        #expect(upstream.requests.isEmpty)
        let follow = try gatewayExchange(port: port,
            "GET /s/OPENAI_API_KEY/models HTTP/1.1\r\nAuthorization: Bearer \(placeholder.text)\r\n\r\n")
        #expect(follow.status == 200)
        #expect(upstream.requests.count == 1)
    }

    @Test func chunkedReadRejectsASizeBeforeItCanOverflowOrPassTheLimit() throws {
        #expect(try readChunkedPayload("1\r\nA\r\n7fffffffffffffff\r\n", limit: 8) == nil)
        #expect(try readChunkedPayload("5\r\nABCDE\r\n0\r\n\r\n", limit: 4) == nil)
        #expect(try readChunkedPayload("3\r\nABC\r\n2\r\nDE\r\n0\r\n\r\n", limit: 4) == nil)
        #expect(try readChunkedPayload("3\r\nABC\r\n1\r\nD\r\n0\r\n\r\n", limit: 4) == Data("ABCD".utf8))
        #expect(try readChunkedPayload("4\r\nWXYZ\r\n0\r\n\r\n", limit: 4) == Data("WXYZ".utf8))
    }

    @Test func aSecondStartReusesThePublishedPort() throws {
        let gateway = SecretGateway(transport: RecordingUpstream().transport) { _ in true }
        let first = try gateway.start().get()
        let second = try gateway.start().get()
        defer { gateway.stop() }
        #expect(first == second)
        #expect(try gatewayExchange(port: first, "GET /nope HTTP/1.1\r\n\r\n").status == 404)
    }

    @Test func overlappingStartsPublishOneListenerAndStopClosesIt() throws {
        let overlap = StartOverlap()
        let gateway = SecretGateway(transport: RecordingUpstream().transport) { _ in true }
        gateway.beforeListenerPublish = { overlap.waitForPeer() }
        let ports = Mutex<[Int]>([])
        let group = DispatchGroup()
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                if case .success(let port) = gateway.start() {
                    ports.withLock { $0.append(port) }
                }
            }
        }
        #expect(group.wait(timeout: .now() + 5) == .success)
        let seen = ports.withLock { $0 }
        #expect(seen.count == 2)
        #expect(Set(seen).count == 1)
        let port = try #require(seen.first)
        #expect(try gatewayExchange(port: port, "GET /nope HTTP/1.1\r\n\r\n").status == 404)
        gateway.beforeListenerPublish = nil
        gateway.stop()
        #expect(portAccepts(port) == false)
        let restarted = try gateway.start().get()
        #expect(try gatewayExchange(port: restarted, "GET /nope HTTP/1.1\r\n\r\n").status == 404)
        gateway.stop()
        #expect(portAccepts(restarted) == false)
    }

    @Test func startBindingWhileStopRunsDoesNotPublishAListener() throws {
        let gateway = SecretGateway(transport: RecordingUpstream().transport) { _ in true }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        gateway.beforeListenerPublish = {
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        let outcome = Mutex<Result<Int, EgressStartError>?>(nil)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            outcome.withLock { $0 = gateway.start() }
        }
        #expect(entered.wait(timeout: .now() + 5) == .success)
        gateway.stop()
        release.signal()
        #expect(group.wait(timeout: .now() + 5) == .success)
        gateway.beforeListenerPublish = nil
        let result = try #require(outcome.withLock { $0 })
        if case .success(let leaked) = result {
            Issue.record("start published port \(leaked) after stop")
            #expect(portAccepts(leaked) == false)
        }
        #expect(gateway.port == nil)
        // A later start still works and stop still closes it.
        let restarted = try gateway.start().get()
        gateway.stop()
        #expect(portAccepts(restarted) == false)
    }
}

/// Two `start` calls block until both have passed the fast path.
private final class StartOverlap: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived = 0
    private let release = DispatchSemaphore(value: 0)

    func waitForPeer() {
        lock.lock()
        arrived += 1
        let turn = arrived
        lock.unlock()
        if turn == 1 {
            _ = release.wait(timeout: .now() + 2)
        } else {
            release.signal()
        }
    }
}

private func readChunkedPayload(_ payload: String, limit: Int) throws -> Data? {
    var fds = [Int32](repeating: -1, count: 2)
    let opened = fds.withUnsafeMutableBufferPointer { buffer -> Int32 in
        guard let base = buffer.baseAddress else { return -1 }
        #if canImport(Darwin)
        return socketpair(AF_UNIX, SOCK_STREAM, 0, base)
        #else
        return socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, base)
        #endif
    }
    try #require(opened == 0)
    defer {
        for fd in fds where fd >= 0 { close(fd) }
    }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    _ = setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    let bytes = Array(payload.utf8)
    let wrote = bytes.withUnsafeBytes { raw -> Int in
        guard let base = raw.baseAddress else { return -1 }
        return write(fds[0], base, raw.count)
    }
    try #require(wrote == bytes.count)
    close(fds[0])
    fds[0] = -1
    return GatewaySocket.Reader(fd: fds[1]).readChunked(limit: limit)
}

private func portAccepts(_ port: Int) -> Bool {
    #if canImport(Darwin)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #else
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var address = sockaddr_in()
    #if canImport(Darwin)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return connected == 0
}
