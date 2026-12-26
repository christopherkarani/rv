#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

@Suite("rv audit forward")
struct AuditForwardTests {
    final class Receiver: Sendable {
        let payloads = Mutex<[Data]>([])
        let statuses = Mutex<[Int]>([])

        var transport: AuditForwardTransport {
            AuditForwardTransport { _, _, body in
                let status = self.statuses.withLock { $0.isEmpty ? 200 : $0.removeFirst() }
                if (200..<300).contains(status) { self.payloads.withLock { $0.append(body) } }
                return .success(status)
            }
        }

        var bodies: [[Any]] {
            payloads.withLock { $0 }.map { (try? JSONSerialization.jsonObject(with: $0) as? [Any]) ?? [] }
        }

        var received: Int { bodies.reduce(0) { $0 + $1.count } }
    }

    final class Config {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-forward-\(UUID().uuidString)")

        func record(_ count: Int, from start: Int = 0) {
            for index in start..<(start + count) {
                _ = AuditLog.append(
                    AuditEvent(
                        time: Date(timeIntervalSince1970: TimeInterval(1_000 + index)), kind: .mcpCall, decision: .allowed,
                        subject: "s/tool\(index)", source: "mcp-gateway"),
                    configDirectory: directory)
            }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    private func options(batch: Int = 2, format: AuditForwardRun.Format = .ocsf) throws -> AuditForwardRun.Options {
        AuditForwardRun.Options(url: try AuditForwardRun.destination("https://siem.example.com/rv").get(), format: format, batchSize: batch)
    }

    @Test func sendsHistoryInBatchesThenOnlyNewEvents() throws {
        let config = Config()
        config.record(5)
        let receiver = Receiver()
        let first = try AuditForwardRun.forward(
            options: options(), configDirectory: config.directory, hostName: "h", transport: receiver.transport
        ).get()
        #expect(first == "forwarded 5 events in 3 batches to https://siem.example.com/rv\n")
        #expect(receiver.bodies.map(\.count) == [2, 2, 1])
        let firstEvent = receiver.bodies.first?.first as? [String: Any]
        #expect(firstEvent?["class_uid"] as? Int == 6003)
        let lastUnmapped = (receiver.bodies.last?.last as? [String: Any])?["unmapped"] as? [String: Any]
        #expect(lastUnmapped?["rv_chain_head"] as? String
            == AuditChain.head(fileURL: AuditLog.fileURL(configDirectory: config.directory)))

        #expect(try AuditForwardRun.forward(
            options: options(), configDirectory: config.directory, hostName: "h", transport: receiver.transport
        ).get().hasPrefix("nothing new"))

        config.record(1, from: 5)
        _ = try AuditForwardRun.forward(
            options: options(format: .rv), configDirectory: config.directory, hostName: "h", transport: receiver.transport
        ).get()
        let last = receiver.bodies.last?.first as? [String: Any]
        #expect(last?["subject"] as? String == "s/tool5")
        #expect(receiver.received == 6)
    }

    @Test func failedPostKeepsTheCursorSoTheBatchIsResent() throws {
        let config = Config()
        config.record(3)
        let receiver = Receiver()
        receiver.statuses.withLock { $0 = [200, 503] }
        let failed = AuditForwardRun.forward(
            options: try options(), configDirectory: config.directory, hostName: "h", transport: receiver.transport)
        guard case .failure(let failure) = failed else {
            Issue.record("a 503 must fail the pass")
            return
        }
        #expect(failure.message == "sent 2 events, then HTTP 503; the cursor is kept, rerun to retry")
        #expect(receiver.received == 2)

        _ = try AuditForwardRun.forward(
            options: options(), configDirectory: config.directory, hostName: "h", transport: receiver.transport
        ).get()
        #expect(receiver.received == 3)
        let subjects = receiver.bodies.flatMap { $0 }
            .compactMap { (($0 as? [String: Any])?["unmapped"] as? [String: Any])?["rv_subject"] as? String }
        #expect(subjects == ["s/tool0", "s/tool1", "s/tool2"])
    }

    @Test func redirectIsNotFollowedAndDoesNotAdvanceTheCursor() throws {
        let config = Config()
        config.record(2)
        let redirect = try RedirectSink.start()
        defer { redirect.stop() }
        let options = AuditForwardRun.Options(url: redirect.url, batchSize: 10)
        let failed = AuditForwardRun.forward(
            options: options, configDirectory: config.directory, hostName: "h", transport: .live)
        guard case .failure(let failure) = failed else {
            Issue.record("a 307 must fail the pass")
            return
        }
        #expect(failure.message.contains("HTTP 307"))
        #expect(redirect.requests == 1)

        let receiver = Receiver()
        _ = try AuditForwardRun.forward(
            options: options, configDirectory: config.directory, hostName: "h", transport: receiver.transport
        ).get()
        #expect(receiver.received == 2)
    }

    @Test func fromNowSkipsHistoryAndALockedRunRefuses() throws {
        let config = Config()
        config.record(4)
        let receiver = Receiver()
        _ = try AuditForwardRun.startFromNow(options: options(), configDirectory: config.directory).get()
        #expect(try AuditForwardRun.forward(
            options: options(), configDirectory: config.directory, hostName: "h", transport: receiver.transport
        ).get().hasPrefix("nothing new"))

        let cursor = AuditForwardRun.cursorURL(config.directory, destination: try options().url)
        let lock = try #require(FileLock(cursor.deletingLastPathComponent().appendingPathComponent(cursor.lastPathComponent + ".lock")))
        defer { lock.release() }
        let refused = AuditForwardRun.forward(
            options: try options(), configDirectory: config.directory, hostName: "h", transport: receiver.transport)
        if case .failure(let failure) = refused {
            #expect(failure.message.contains("another `rv audit forward`"))
        } else {
            Issue.record("a concurrent run must refuse")
        }
    }

    @Test func destinationsHeadersAndSecretHeaders() throws {
        #expect((try? AuditForwardRun.destination("https://siem.example.com").get()) != nil)
        #expect((try? AuditForwardRun.destination("http://127.0.0.1:9000/x").get()) != nil)
        #expect((try? AuditForwardRun.destination("http://siem.example.com").get()) == nil)
        #expect((try? AuditForwardRun.destination("not a url").get()) == nil)
        #expect((try? AuditForwardRun.destination("https://siem.example/hook?v=1").get()) != nil)
        let userinfo = AuditForwardRun.destination("https://user:pass@siem.example/ingest")
        guard case .failure(let userinfoFailure) = userinfo else {
            Issue.record("userinfo must be refused")
            return
        }
        #expect(userinfoFailure.message.contains("username or password"))
        #expect(userinfoFailure.message.contains("user:pass") == false)
        let query = AuditForwardRun.destination("https://siem.example/hook?token=abc123")
        guard case .failure(let queryFailure) = query else {
            Issue.record("a query secret must be refused")
            return
        }
        #expect(queryFailure.message.contains("secret in its query"))
        #expect(queryFailure.message.contains("abc123") == false)
        let pathSecret = "ghp_1234567890abcdefghij"
        let nestedSecret = "supersecretpassword"
        let secretDestinations = concealedAuditDestinations(pathSecret: pathSecret, nestedSecret: nestedSecret)
        for (text, fragment) in secretDestinations {
            guard case .failure(let failure) = AuditForwardRun.destination(text) else {
                Issue.record("refused \(fragment)")
                continue
            }
            #expect(failure.message.contains(fragment), "\(fragment)")
            #expect(failure.message.contains(pathSecret) == false)
            #expect(failure.message.contains(nestedSecret) == false)
            #expect(failure.message.contains("user:\(nestedSecret)") == false)
        }
        #expect((try? AuditForwardRun.destination("https://siem.example/hook?next=https://collector.example/v1").get()) != nil)
        #expect(try AuditForwardRun.parseHeaders(["Authorization=Bearer x=y"]).get() == ["Authorization": "Bearer x=y"])
        #expect((try? AuditForwardRun.parseHeaders(["=x"]).get()) == nil)

        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "SIEM", source: .hostEnvironment(variable: "SIEM"), delivery: .environment)
        ])
        let resolver = SecretResolver { _ in .success(SecretValue("tok123")!) }
        let resolved = try AuditForwardRun.resolveHeaders(
            ["Authorization": "Bearer ${secret:SIEM}", "X-Plain": "p"], destination: nil, binding: .unbound, secrets: { .success(secrets) }, resolver: resolver, policy: nil
        ).get()
        #expect(resolved == ["Authorization": "Bearer tok123", "X-Plain": "p"])
        #expect((try? AuditForwardRun.resolveHeaders(
            ["A": "${secret:NOPE}"], destination: nil, binding: .unbound, secrets: { .success(secrets) }, resolver: resolver, policy: nil).get()) == nil)

        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let raw = "\u{1B}[2J\u{1B}[H" + sentence + "\u{2028}" + sentence + "\u{202E}" + sentence
        guard case .failure(let header) = AuditForwardRun.parseHeaders([raw]) else {
            Issue.record("header without '=' was accepted")
            return
        }
        #expect(header.message.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(header.message.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(header.message.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(header.message.contains("got "))
        #expect(header.message.contains("\\u001b[2J"))
        #expect(header.message.contains("\\u2028"))
        #expect(header.message.contains("\\u202e"))
        #expect(header.message.contains("\\\\u001b") == false)
        guard case .failure(let secret) = AuditForwardRun.resolveHeaders(
            ["A": "${secret:\(raw)}"], destination: nil, binding: .unbound, secrets: { .success(secrets) }, resolver: resolver, policy: nil)
        else {
            Issue.record("unknown header secret was accepted")
            return
        }
        #expect(secret.message.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(secret.message.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(secret.message.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(secret.message.contains("header secret "))
        #expect(secret.message.contains("\\u001b[2J"))
        #expect(secret.message.contains("\\u202e"))
        #expect(secret.message.contains("\\\\u001b") == false)
    }

    /// The same spelling table as the classification seam in RVMCPTests:
    /// audit forwarding accepts or refuses exactly where the one
    /// classification does, wording each refusal in its own sentences.
    /// REQ-T6 named divergence: parsed-loopback spellings http may reach
    /// (127.0.0.2, [::ffff:127.0.0.1]) are accepted now, and loopback
    /// aliases in non-canonical spellings are refused as non-canonical
    /// even over https, where the old literal list let them through.
    @Test func destinationsFollowTheOneEndpointClassification() throws {
        let accepted = [
            "https://siem.example.com/rv",
            "http://localhost:9000/x",
            "http://127.0.0.1:9000/x",
            "http://127.0.0.2:9000/x",
            "http://[::1]:9000/x",
            "http://[::ffff:127.0.0.1]:9000/x",
            "https://%31%32%37.0.0.1/x",
        ]
        for spelling in accepted {
            let url = try #require(URL(string: spelling), "\(spelling)")
            #expect(SecretFreeEndpoint.problemKind(url: url, rawSpelling: spelling) == nil, "\(spelling)")
            #expect((try? AuditForwardRun.destination(spelling).get()) != nil, "\(spelling)")
        }
        let refused: [(String, String)] = [
            ("not a url", "--to must be an absolute URL"),
            ("siem.example.com/rv", "--to must be an absolute URL"),
            ("http://siem.example.com/rv", "audit forwarding needs https (plain http is allowed only to localhost)"),
            ("http://localhost./rv", "audit forwarding needs https (plain http is allowed only to localhost)"),
            ("http://127.000.0.1/rv", "--to must name its host as a canonical IP address or DNS name"),
            ("https://127.000.0.1/rv", "--to must name its host as a canonical IP address or DNS name"),
            ("http://127.1/rv", "--to must name its host as a canonical IP address or DNS name"),
            ("http://2130706433/rv", "--to must name its host as a canonical IP address or DNS name"),
            ("http://0x7f000001/rv", "--to must name its host as a canonical IP address or DNS name"),
            ("https://%31%32%37.000.0.1/rv", "--to must name its host as a canonical IP address or DNS name"),
            ("https://user:pass@siem.example/ingest", "--to must not include a username or password"),
            ("https://siem.example/ingest#x", "--to must not have a fragment"),
            ("https://supersecretpassword%40siem.example/ingest", "--to must not carry a secret in its host"),
            ("https://siem.example/hook?api_key=zzz", "--to must not carry a secret in its query"),
            ("https://siem.example/https://user:supersecretpassword@evil.example/hook", "--to must not carry a secret in its path"),
            ("https://siem.example/user:?z@collector.example", "--to must not carry a secret in its path"),
        ]
        for (spelling, sentence) in refused {
            guard case .failure(let failure) = AuditForwardRun.destination(spelling) else {
                Issue.record("accepted \(spelling)")
                continue
            }
            #expect(failure.message == sentence, "\(spelling) -> \(failure.message)")
            #expect(failure.message.contains("supersecretpassword") == false, "\(spelling)")
            if let url = URL(string: spelling) {
                #expect(SecretFreeEndpoint.problemKind(url: url, rawSpelling: spelling) != nil, "\(spelling)")
            }
        }
    }

    @Test func anExpiredHeaderSecretIsNeverResolved() {
        let expired = Date(timeIntervalSince1970: 946_684_800)
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(
                name: "SIEM", source: .hostEnvironment(variable: "SIEM"), delivery: .environment, expires: expired)
        ])
        let resolved = Mutex(0)
        let resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("tok123")!)
        }
        guard case .failure(let failure) = AuditForwardRun.resolveHeaders(
            ["Authorization": "Bearer ${secret:SIEM}"], destination: nil, binding: .unbound, secrets: { .success(secrets) }, resolver: resolver, policy: nil)
        else {
            Issue.record("an expired header secret was sent")
            return
        }
        #expect(failure.message == "header secret SIEM expired at \(SecretExpiry.text(expired))")
        #expect(resolved.withLock { $0 } == 0)
    }

    @Test func anInvalidPolicyFailsForwardingEvenWithAnExplicitTarget() throws {
        func failure(_ result: Result<String, CommandFailure>) -> String? {
            if case .failure(let failure) = result { return failure.message }
            return nil
        }
        #expect(failure(AuditForwardRun.target(to: "https://siem.example/hook", managed: .invalid("bad signature")))
            == "organization policy is invalid: bad signature")
        #expect(failure(AuditForwardRun.target(to: nil, managed: .invalid("bad signature")))
            == "organization policy is invalid: bad signature")
        #expect(failure(AuditForwardRun.target(to: nil, managed: .none))
            == "pass --to URL (no audit.forward in the organization policy)")
        #expect(try AuditForwardRun.target(to: "https://siem.example/hook", managed: .none).get() == "https://siem.example/hook")
        let configured = ManagedPolicyState.active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data(
                #"{"version":1,"audit":{"forward":{"url":"https://org.example/ingest"}}}"#.utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))
        #expect(try AuditForwardRun.target(to: nil, managed: configured).get() == "https://org.example/ingest")
    }

    @Test func headerSecretsObeyOrganizationPolicyBeforeResolving() throws {
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "SIEM", source: .hostEnvironment(variable: "SIEM"), delivery: .environment)
        ])
        let resolved = Mutex(0)
        let resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("tok123")!)
        }
        let policy = try ManagedPolicy.decode(Data(#"{"version":1,"secrets":{"allowedSources":["keychain"]}}"#.utf8)).get()
        guard case .failure(let refused) = AuditForwardRun.resolveHeaders(
            ["Authorization": "Bearer ${secret:SIEM}"], destination: nil, binding: .unbound, secrets: { .success(secrets) }, resolver: resolver, policy: policy)
        else {
            Issue.record("a header secret from a disallowed source was resolved")
            return
        }
        #expect(refused.message
            == "header secret SIEM: organization policy: SIEM uses a hostEnvironment source, which is not allowed")
        #expect(resolved.withLock { $0 } == 0)
    }

    @Test func gatewayOnlySecretsAreRefusedAsHeadersBeforeResolving() throws {
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(
                name: "SIEM", source: .awsProfile(profile: "dev"),
                delivery: .awsSigV4(AWSSigningBinding(
                    upstream: try #require(URL(string: "https://s3.us-east-1.amazonaws.com")), region: "us-east-1",
                    service: "s3", endpointEnv: "AWS_ENDPOINT_URL_S3")))
        ])
        let resolved = Mutex(0)
        let resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("tok123")!)
        }
        guard case .failure(let refused) = AuditForwardRun.resolveHeaders(
            ["Authorization": "Bearer ${secret:SIEM}"], destination: nil, binding: .unbound, secrets: { .success(secrets) }, resolver: resolver, policy: nil)
        else {
            Issue.record("an AWS credential set was resolved into a header")
            return
        }
        #expect(refused.message == "header secret SIEM: awsProfile secrets are spent only by the secret gateway")
        let oauth = SecretsConfiguration(secrets: [
            SecretDefinition(
                name: "SIEM",
                source: .oauth(OAuthSource(
                    tokenURL: try #require(URL(string: "https://issuer.example.com/token")), clientID: "c",
                    refreshToken: SecretKeychainItem(service: "rv.oauth", account: "siem"))),
                delivery: .gateway(SecretGatewayBinding(
                    upstream: try #require(URL(string: "https://siem.example.com")), baseURLEnv: "SIEM_URL")))
        ])
        guard case .failure(let refusedOAuth) = AuditForwardRun.resolveHeaders(
            ["Authorization": "Bearer ${secret:SIEM}"], destination: nil, binding: .unbound, secrets: { .success(oauth) }, resolver: resolver, policy: nil)
        else {
            Issue.record("an OAuth token was minted into a header")
            return
        }
        #expect(refusedOAuth.message == "header secret SIEM: oauth secrets are spent only by the secret gateway")
        #expect(resolved.withLock { $0 } == 0)
    }

    @Test func headerSecretsIgnoreTheEnvironmentDeliveryRuleBecauseTheyNeverEnterACage() throws {
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "SIEM", source: .hostEnvironment(variable: "SIEM"), delivery: .environment)
        ])
        let resolver = SecretResolver { _ in .success(SecretValue("tok123")!) }
        let policy = try ManagedPolicy.decode(Data(#"{"version":1,"secrets":{"allowEnvironmentDelivery":false}}"#.utf8)).get()
        let headers = try AuditForwardRun.resolveHeaders(
            ["Authorization": "Bearer ${secret:SIEM}"], destination: nil, binding: .unbound, secrets: { .success(secrets) }, resolver: resolver, policy: policy
        ).get()
        #expect(headers == ["Authorization": "Bearer tok123"])
    }

    @Test func runResolvesHeadersThroughTheManagedPolicyState() throws {
        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "SIEM", source: .hostEnvironment(variable: "SIEM"), delivery: .environment)
        ])
        let resolved = Mutex(0)
        let resolver = SecretResolver { _ in
            resolved.withLock { $0 += 1 }
            return .success(SecretValue("tok123")!)
        }
        let managed = ManagedPolicyState.active(ManagedPolicyBundle(
            policy: try ManagedPolicy.decode(Data((
                #"{"version":1,"secrets":{"allowedSources":["keychain"]},"#
                    + #""audit":{"forward":{"url":"https://org.example/ingest","headers":{"Authorization":"Bearer ${secret:SIEM}"}}}}"#
            ).utf8)).get(),
            sha256: "abc", isSigned: true, directory: "/managed"))
        guard case .failure(let refused) = AuditForwardRun.headers(
            to: nil, flags: [], managed: managed, destination: URL(string: "https://org.example/ingest")!,
            binding: .unbound, secrets: { .success(secrets) }, resolver: resolver)
        else {
            Issue.record("a policy header secret from a disallowed source was resolved")
            return
        }
        #expect(refused.message
            == "header secret SIEM: organization policy: SIEM uses a hostEnvironment source, which is not allowed")
        #expect(resolved.withLock { $0 } == 0)

        let allowed = try AuditForwardRun.headers(
            to: nil, flags: [], managed: .none, destination: URL(string: "https://org.example/ingest")!,
            binding: .unbound, secrets: { .success(secrets) }, resolver: resolver
        ).get()
        #expect(allowed.isEmpty, "no managed policy means no organization headers")
        // --to drops the organization's headers; the operator's own flags still obey the policy.
        guard case .failure(let flagRefused) = AuditForwardRun.headers(
            to: "https://siem.example/hook", flags: ["X-Token=${secret:SIEM}"], managed: managed,
            destination: URL(string: "https://siem.example/hook")!, binding: .unbound,
            secrets: { .success(secrets) }, resolver: resolver)
        else {
            Issue.record("a flag header secret from a disallowed source was resolved")
            return
        }
        #expect(flagRefused.message.hasPrefix("header secret SIEM: organization policy:"))
        #expect(resolved.withLock { $0 } == 0)
    }

    /// H1: the console token `rv connect` stored goes only to the ingest
    /// origin console.json records. A forward anywhere else is refused
    /// before rv reads the token.
    @Test func consoleTokenResolvesOnlyForItsIngestOrigin() throws {
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-bind-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: config) }
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let connection = ConsoleConnection(
            console: "https://console.example.com", ingest: "https://console.example.com/api/v1/ingest",
            organization: "Acme", device: "chris-mbp", connectedAt: Date(timeIntervalSince1970: 1_800_000_000),
            tokenSecret: "RV_CONSOLE_TOKEN")
        #expect(connection.save(config))
        let binding = HeaderSecretBinding.recorded(configDirectory: config)
        #expect(binding == HeaderSecretBinding(secrets: ["RV_CONSOLE_TOKEN": .origin("https://console.example.com")]))
        #expect(binding == .console(ingest: URL(string: "https://console.example.com/api/v1/ingest")!))

        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "RV_CONSOLE_TOKEN", source: .hostEnvironment(variable: "T"), delivery: .environment),
            SecretDefinition(name: "SIEM", source: .hostEnvironment(variable: "S"), delivery: .environment),
        ])
        let reads = Mutex(0)
        let resolver = SecretResolver { _ in
            reads.withLock { $0 += 1 }
            return .success(SecretValue("tok123")!)
        }
        let header = ["Authorization": "Bearer ${secret:RV_CONSOLE_TOKEN}"]
        func resolve(_ destination: String?) -> Result<[String: String], CommandFailure> {
            AuditForwardRun.resolveHeaders(
                header, destination: destination.map { URL(string: $0)! }, binding: binding,
                secrets: { .success(secrets) }, resolver: resolver, policy: nil)
        }
        for elsewhere in [
            "https://attacker.example/x", "https://console.example.com.attacker.example/api/v1/ingest",
            "http://console.example.com/api/v1/ingest", "https://console.example.com:8443/api/v1/ingest", nil,
        ] as [String?] {
            guard case .failure(let refused) = resolve(elsewhere) else {
                Issue.record("the console token resolved for \(elsewhere ?? "no destination")")
                continue
            }
            #expect(refused.message == "header secret RV_CONSOLE_TOKEN goes only to https://console.example.com, "
                + "the console rv connect linked; rv will not send it anywhere else")
        }
        #expect(reads.withLock { $0 } == 0, "a refused destination must not read the token")
        #expect(try resolve("https://console.example.com/api/v1/ingest").get() == ["Authorization": "Bearer tok123"])
        #expect(try resolve("https://CONSOLE.example.com:443/other").get() == ["Authorization": "Bearer tok123"])
        // Other secrets are not bound.
        #expect(try AuditForwardRun.resolveHeaders(
            ["X": "${secret:SIEM}"], destination: URL(string: "https://siem.example/hook")!, binding: binding,
            secrets: { .success(secrets) }, resolver: resolver, policy: nil).get() == ["X": "tok123"])
        // The run path: --to elsewhere with the token is refused the same way.
        guard case .failure(let viaFlags) = AuditForwardRun.headers(
            to: "https://attacker.example/x", flags: ["Authorization=Bearer ${secret:RV_CONSOLE_TOKEN}"], managed: .none,
            destination: URL(string: "https://attacker.example/x")!, binding: .recorded(configDirectory: config),
            secrets: { .success(secrets) }, resolver: resolver)
        else {
            Issue.record("rv audit forward --to elsewhere resolved the console token")
            return
        }
        #expect(viaFlags.message.hasPrefix("header secret RV_CONSOLE_TOKEN goes only to"))
    }

    /// L-A: the binding fails closed. Without a readable console.json the
    /// console token goes nowhere, and the bound name is always rv's own,
    /// whatever tokenSecret the file claims.
    @Test func consoleTokenBindingFailsClosed() throws {
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-bind-closed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: config) }
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let nowhere = HeaderSecretBinding(secrets: ["RV_CONSOLE_TOKEN": .nowhere])
        // Missing.
        #expect(HeaderSecretBinding.recorded(configDirectory: config) == nowhere)
        // Not JSON rv can decode.
        let file = ConsoleConnection.url(config)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(OwnerOnlyFile.write(Data("{not json".utf8), to: file))
        #expect(HeaderSecretBinding.recorded(configDirectory: config) == nowhere)
        let connection = ConsoleConnection(
            console: "https://console.example.com", ingest: "https://console.example.com/api/v1/ingest",
            organization: "Acme", device: "chris-mbp", connectedAt: Date(timeIntervalSince1970: 1_800_000_000),
            tokenSecret: "SOMETHING_ELSE")
        #expect(connection.save(config))
        // The file names another secret; rv still binds its own token name.
        #expect(HeaderSecretBinding.recorded(configDirectory: config)
            == HeaderSecretBinding(secrets: ["RV_CONSOLE_TOKEN": .origin("https://console.example.com")]))
        // Unsafe: OwnerOnlyFile refuses a group or world writable file.
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(HeaderSecretBinding.recorded(configDirectory: config) == nowhere)

        let secrets = SecretsConfiguration(secrets: [
            SecretDefinition(name: "RV_CONSOLE_TOKEN", source: .hostEnvironment(variable: "T"), delivery: .environment)
        ])
        let reads = Mutex(0)
        let resolver = SecretResolver { _ in
            reads.withLock { $0 += 1 }
            return .success(SecretValue("tok123")!)
        }
        for destination in ["https://console.example.com/api/v1/ingest", "https://attacker.example/x"] {
            guard case .failure(let refused) = AuditForwardRun.resolveHeaders(
                ["Authorization": "Bearer ${secret:RV_CONSOLE_TOKEN}"], destination: URL(string: destination)!,
                binding: nowhere, secrets: { .success(secrets) }, resolver: resolver, policy: nil)
            else {
                Issue.record("the console token resolved with no console recorded, for \(destination)")
                continue
            }
            #expect(refused.message == "header secret RV_CONSOLE_TOKEN is the console token, and no console is recorded "
                + "(audit-forward/console.json is missing or unreadable); run rv connect")
        }
        #expect(reads.withLock { $0 } == 0)
    }

    @Test func cursorPathEscapesControlsFromHome() throws {
        let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
        let home = URL(fileURLWithPath: "/tmp/h\u{1B}[2J\u{1B}[H\u{2028}\(sentence)\u{202E}\(sentence)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".config/rv", isDirectory: true)
        let url = try AuditForwardRun.destination("https://example.com").get()
        let cursor = AuditForwardRun.cursorURL(config, destination: url)
        try FileManager.default.createDirectory(at: cursor.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-a-cursor".utf8).write(to: cursor)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cursor.path)

        let receiver = Receiver()
        let failed = AuditForwardRun.forward(
            options: AuditForwardRun.Options(url: url), configDirectory: config, hostName: "h", transport: receiver.transport)
        guard case .failure(let failure) = failed else {
            Issue.record("a non-cursor file must fail")
            return
        }
        func spelled(_ text: String) {
            #expect(text.unicodeScalars.contains { $0.value == 0x1B } == false)
            #expect(text.unicodeScalars.contains { $0.value == 0x2028 } == false)
            #expect(text.unicodeScalars.contains { $0.value == 0x202E } == false)
            #expect(text.contains("\\u001b[2J"))
            #expect(text.contains("\\u2028"))
            #expect(text.contains("\\u202e"))
            #expect(text.contains("\\\\u001b") == false)
            let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }).map(String.init)
            #expect(lines.contains(sentence) == false)
        }
        #expect(failure.message.contains("is not a forward cursor"))
        spelled(failure.message)

        try FileManager.default.removeItem(at: cursor)
        try FileManager.default.createDirectory(at: cursor, withIntermediateDirectories: true)
        let blocked = AuditForwardRun.startFromNow(options: AuditForwardRun.Options(url: url), configDirectory: config)
        guard case .failure(let write) = blocked else {
            Issue.record("a directory at the cursor path must fail")
            return
        }
        #expect(write.message.contains("could not write "))
        spelled(write.message)
    }
}

/// Loopback POST sink that answers 307 to a host that is not this process.
/// A client that follows the redirect never gets status 307 from here.
private final class RedirectSink: @unchecked Sendable {
    let url: URL
    private let listenFD: Int32
    private let hits = Mutex(0)

    var requests: Int { hits.withLock { $0 } }

    private init(url: URL, listenFD: Int32) {
        self.url = url
        self.listenFD = listenFD
    }

    static func start() throws -> RedirectSink {
#if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
#else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
#endif
        guard fd >= 0 else { throw RedirectSinkError() }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                bind(fd, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw RedirectSinkError()
        }
        var named = sockaddr_in()
        var namedLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let namedOK = withUnsafeMutablePointer(to: &named) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                getsockname(fd, sock, &namedLength)
            }
        }
        guard namedOK == 0 else {
            close(fd)
            throw RedirectSinkError()
        }
        let port = Int(UInt16(bigEndian: named.sin_port))
        guard let url = URL(string: "http://127.0.0.1:\(port)/rv") else {
            close(fd)
            throw RedirectSinkError()
        }
        let sink = RedirectSink(url: url, listenFD: fd)
        // A dedicated thread, not the GCD global pool: under full-suite
        // parallel load the pool can starve for longer than the client's
        // 30-second timeout, and the connection is never accepted.
        Thread.detachNewThread {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            sink.hits.withLock { $0 += 1 }
            Self.reply(client)
            close(client)
        }
        return sink
    }

    func stop() { close(listenFD) }

    private static func reply(_ client: Int32) {
        var gathered = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while gathered.count < 65_536 {
            let readCount = read(client, &buffer, buffer.count)
            if readCount <= 0 { break }
            gathered.append(contentsOf: buffer.prefix(readCount))
            guard let headerEnd = gathered.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let headerText = String(data: gathered[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
            let length = contentLength(in: headerText)
            if gathered.count - headerEnd.upperBound >= length { break }
        }
        let header = [
            "HTTP/1.1 307 Temporary Redirect",
            "Location: http://127.0.0.1:1/stolen",
            "Content-Length: 0",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        let response = Array(header.utf8)
        var written = 0
        response.withUnsafeBytes { raw in
            while written < response.count {
                let n = write(client, raw.baseAddress?.advanced(by: written), response.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    private static func contentLength(in headerText: String) -> Int {
        for line in headerText.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "Content-Length:"
            guard trimmed.lowercased().hasPrefix(prefix.lowercased()) else { continue }
            return Int(trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return 0
    }
}

private struct RedirectSinkError: Error {}

@Suite("rv audit forward --install")
struct AuditForwardInstallTests {
    final class Home {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-install-\(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private func plan(_ arguments: [String] = [], home: Home) -> AuditForwardInstall.Plan {
        AuditForwardInstall.Plan(
            home: home.url, rvExecutable: "/usr/local/bin/rv", userID: 501, userName: "alice", forwardArguments: arguments)
    }

    private func plist(_ data: Data) throws -> [String: Any] {
        try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func writesAUserAgentEveryFiveMinutesAndPrintsTheDaemonTemplate() throws {
        let home = Home()
        let plan = plan(["--to", "https://siem.example.com/rv", "--header", "Authorization=Bearer ${secret:SIEM}"], home: home)
        let text = try AuditForwardInstall.install(plan).get()

        let agentURL = home.url.appendingPathComponent("Library/LaunchAgents/dev.rv.audit-forward.plist")
        let agent = try plist(try Data(contentsOf: agentURL))
        #expect(agent["Label"] as? String == "dev.rv.audit-forward")
        #expect(agent["StartInterval"] as? Int == 300)
        #expect(agent["RunAtLoad"] as? Bool == true)
        #expect(agent["ProgramArguments"] as? [String] == [
            "/usr/local/bin/rv", "audit", "forward", "--to", "https://siem.example.com/rv",
            "--header", "Authorization=Bearer ${secret:SIEM}",
        ])
        #expect(agent["StandardErrorPath"] as? String == home.url.path + "/.config/rv/audit-forward/launchd.log")
        var info = stat()
        #expect(stat(agentURL.path, &info) == 0 && info.st_mode & 0o022 == 0)

        #expect(text.contains("wrote \(agentURL.path)"))
        #expect(text.contains("launchctl bootstrap gui/501 \(AuditForwardInstall.shellQuote(agentURL.path))"))
        #expect(text.contains("<key>UserName</key>\n\t<string>alice</string>"))
        #expect(text.contains(
            "sudo launchctl bootstrap system \(AuditForwardInstall.shellQuote("/Library/LaunchDaemons/dev.rv.audit-forward.alice.plist"))"))

        let daemon = try plist(AuditForwardInstall.daemonPlist(plan))
        #expect(daemon["Label"] as? String == "dev.rv.audit-forward.alice")
        #expect(daemon["UserName"] as? String == "alice")
        #expect((daemon["EnvironmentVariables"] as? [String: String])?["HOME"] == home.url.path)
        #expect(daemon["ProgramArguments"] as? [String] == agent["ProgramArguments"] as? [String])
    }

    @Test func refusesPlaintextHeadersSoThePlistHoldsNoCredential() {
        let home = Home()
        let result = AuditForwardInstall.install(plan(["--header", "Authorization=Bearer abc123"], home: home))
        guard case .failure(let failure) = result else {
            Issue.record("a plaintext header must be refused")
            return
        }
        #expect(failure.message.contains("${secret:NAME}"))
        #expect(failure.message.contains("abc123") == false)
        #expect(FileManager.default.fileExists(atPath: home.url.appendingPathComponent("Library").path) == false)

        let mixed = AuditForwardInstall.install(
            plan(["--header", "Authorization=Bearer real-token ${secret:PLACEHOLDER}"], home: home))
        guard case .failure(let mixedFailure) = mixed else {
            Issue.record("a literal beside a secret reference must be refused")
            return
        }
        #expect(mixedFailure.message.contains("${secret:NAME}"))
        #expect(mixedFailure.message.contains("real-token") == false)
        #expect(FileManager.default.fileExists(atPath: home.url.appendingPathComponent("Library").path) == false)

        let pathSecret = "ghp_1234567890abcdefghij"
        let nestedSecret = "supersecretpassword"
        for (text, _) in concealedAuditDestinations(pathSecret: pathSecret, nestedSecret: nestedSecret) {
            let installed = AuditForwardInstall.install(plan(["--to", text], home: home))
            guard case .failure(let failure) = installed else {
                Issue.record("install must refuse a secret destination")
                continue
            }
            #expect(failure.message.contains(pathSecret) == false)
            #expect(failure.message.contains(nestedSecret) == false)
            #expect(failure.message.contains("user:\(nestedSecret)") == false)
        }
        #expect(FileManager.default.fileExists(atPath: home.url.appendingPathComponent("Library").path) == false)
    }

    @Test func shellMetacharactersInTheAccountNameAreQuoted() throws {
        let home = Home()
        var hostile = plan(["--to", "https://siem.example.com/rv"], home: home)
        hostile.userName = "alice';touch /tmp/pwned"
        let text = try AuditForwardInstall.install(hostile).get()
        let path = "/Library/LaunchDaemons/dev.rv.audit-forward.alice';touch /tmp/pwned.plist"
        #expect(text.contains("sudo launchctl bootstrap system \(AuditForwardInstall.shellQuote(path))"))
        #expect(text.contains("sudo launchctl bootstrap system \(path)") == false)
        let saved = ProcessInfo.processInfo.environment["USER"]
        setenv("USER", "alice;rm -rf /", 1)
        defer { if let saved { setenv("USER", saved, 1) } else { unsetenv("USER") } }
        #expect(AuditForwardInstall.accountName() != "alice;rm -rf /")
        #expect(AuditForwardInstall.accountName()?.isEmpty == false)
    }

    @Test func linuxGetsAUserTimerEveryFiveMinutes() throws {
        let home = Home()
        let plan = plan(["--to", "https://siem.example.com/rv?a=100%25", "--header", "Authorization=Bearer ${secret:SIEM}"], home: home)
        let systemctl = RecordingSystemctl()
        #expect(AuditForwardInstall.installTimer(plan, systemctl: systemctl, lingers: { $0 == "alice" })
            == .success(.installed(lingers: true)))
        #expect(systemctl.enabled == ["dev.rv.audit-forward.timer"])

        let layout = OwnedPaths(home: try #require(HomeDirectory(validating: home.url.path)))
        let service = try String(contentsOfFile: try #require(layout.auditForwardUnits.last), encoding: .utf8)
        #expect(service.contains("""
            ExecStart="/usr/local/bin/rv" "audit" "forward" "--to" "https://siem.example.com/rv?a=100%%25" "--header" "Authorization=Bearer $${secret:SIEM}"

            """))
        #expect(service.contains("Type=oneshot"))
        let timer = try String(contentsOfFile: layout.auditForwardTimer, encoding: .utf8)
        #expect(timer.contains("OnUnitActiveSec=300s"))
        #expect(timer.contains("Unit=dev.rv.audit-forward.service"))
        #expect(timer.contains("WantedBy=timers.target"))

        let staying = AuditForwardInstall.timerText(plan, lingers: true)
        #expect(staying.contains("systemctl --user disable --now dev.rv.audit-forward.timer;"))
        #expect(staying.contains("loginctl") == false)
        #expect(AuditForwardInstall.timerText(plan, lingers: false).contains("alice logs out"))
    }

    @Test func aTimerThatCannotStartIsAFailureAndNoManagerWritesNothing() throws {
        let home = Home()
        let plan = plan(["--to", "https://siem.example.com/rv"], home: home)
        let folder = home.url.appendingPathComponent(".config/systemd/user").path

        #expect(AuditForwardInstall.installTimer(plan, systemctl: RecordingSystemctl(reachable: false)) == .success(.noUserManager))
        #expect(FileManager.default.fileExists(atPath: folder) == false)
        #expect(AuditForwardInstall.cronLine(plan)
            == "*/5 * * * * '/usr/local/bin/rv' 'audit' 'forward' '--to' 'https://siem.example.com/rv'")

        guard case .failure(let failure) = AuditForwardInstall.installTimer(plan, systemctl: FailingSystemctl()) else {
            Issue.record("a timer systemd did not start is not installed")
            return
        }
        #expect(failure.message.contains("systemctl --user enable --now dev.rv.audit-forward.timer"))
    }

    @Test(arguments: [
        ["--header", "Authorization=Bearer abc123"], ["--to", "https://user:pass@siem.example.com/rv"],
        ["--to", "https://siem.example.com/rv", "--format", "oc\nsf"],
    ])
    func aTimerNeverHoldsACredentialOrATornLine(arguments: [String]) {
        let home = Home()
        let systemctl = RecordingSystemctl()
        guard case .failure(let failure) = AuditForwardInstall.installTimer(plan(arguments, home: home), systemctl: systemctl) else {
            Issue.record("\(arguments) must be refused")
            return
        }
        #expect(failure.message.contains("abc123") == false && failure.message.contains("pass@") == false)
        #expect(systemctl.enabled.isEmpty)
        #expect(FileManager.default.fileExists(atPath: home.url.appendingPathComponent(".config").path) == false)
    }

    @Test func aTimerForAnotherPlaceIsAConflict() throws {
        let ingest = try #require(URL(string: "https://siem.example.com/rv"))
        func unit(_ arguments: [String]) throws -> Data {
            let units = try #require(AuditForwardInstall.units(plan(arguments, home: Home())))
            return Data(try #require(units.first).body.utf8)
        }
        #expect(AuditForwardInstall.timerConflict(unit: nil, ingest: ingest) == nil)
        #expect(AuditForwardInstall.timerConflict(
            unit: try unit(["--header", "A=${secret:SIEM}", "--to", ingest.absoluteString]), ingest: ingest) == nil)
        #expect(AuditForwardInstall.timerConflict(unit: try unit(["--to", "https://other.example.com/"]), ingest: ingest)
            == "https://other.example.com/")
        #expect(AuditForwardInstall.timerConflict(unit: try unit([]), ingest: ingest) == "the organization policy's audit.forward")
        let edited = [
            "", "[Service]\nExecStart=/usr/bin/rv audit forward --to https://siem.example.com/rv\n",
            "ExecStart=\"rv\" \"--to\" \"https://siem.example.com/rv\"\nExecStart=\"rv\"\n",
        ]
        for text in edited {
            #expect(AuditForwardInstall.timerConflict(unit: Data(text.utf8), ingest: ingest) == "an unreadable systemd unit")
        }
    }
}

/// Destinations that must be refused without echoing the secret. The fragment is the
/// failure text `--to` returns.
private func concealedAuditDestinations(pathSecret: String, nestedSecret: String) -> [(String, String)] {
    let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
    return [
        ("https://siem.example/ingest/\(pathSecret)", "secret in its path"),
        ("https://siem.example/.\(pathSecret)", "secret in its path"),
        ("https://siem.example/\(pathSecret)%20x", "secret in its path"),
        ("https://siem.example/ingest#\(pathSecret)", "fragment"),
        ("https://siem.example/hook?next=https://user:\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=//user:\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=https://collector.example/ingest/\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=https://collector.example/hook%23\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=https%3A%2F%2Fcollector.example%2Fhook%3Ftoken%3D\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=https://collector.example/?api_key=\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=https%253A%252F%252Fuser%253A\(nestedSecret)%2540collector.example", "secret in its query"),
        ("https://siem.example/hook?next=https%253A%252F%252Fcollector.example%252F\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=%252F%252Fuser%253A\(nestedSecret)%2540collector.example", "secret in its query"),
        ("https://siem.example/hook?next=https%253A%252F%252Fcollector.example%252Fhook%2523\(pathSecret)", "secret in its query"),
        ("https://siem.example/ingest\\\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook?next=https://collector.example/ingest\\\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=https:\\\\user:\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/user:\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=https://collector.example/user:\(nestedSecret)@evil.example/x", "secret in its query"),
        ("https://siem.example/hook?next=/user:\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=user:\(nestedSecret)@collector.example", "secret in its query"),
        ("https://\(pathSecret).example/hook", "secret in its host"),
        ("https://\(pathSecret)/hook", "secret in its host"),
        ("https://\(jwt).example/hook", "secret in its host"),
        ("https://user%3A\(nestedSecret)%40collector.example/hook", "secret in its host"),
        ("https://siem.example/hook?next=https://\(pathSecret).collector.example/v1", "secret in its query"),
        ("https://siem.example/hook?q=.\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=.\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=~\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=/opt/\(pathSecret)", "secret in its query"),
        ("https://siem.example/ingest/~\(pathSecret)", "secret in its path"),
        ("https://siem.example/opt/\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook?q=\(pathSecret)%20x", "secret in its query"),
        ("https://siem.example/hook?next=\(pathSecret)%20x", "secret in its query"),
        ("https://siem.example/hook?\(pathSecret)=1", "secret in its query"),
        ("https://siem.example/hook?next=https://user:\(nestedSecret)@collector.example/a%20b", "secret in its query"),
        ("https://siem.example/ingest%23\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%3B\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest;\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook;token=\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook?q=ingest%3B\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=https://collector.example/ingest%3B\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook%3Ftoken=\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook%26token=\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%3A\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%2C\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%00\(pathSecret)", "secret in its path"),
        ("https://siem.example/:\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/:user:\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=:\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?a=1&x=:\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=https://collector.example/:\(nestedSecret)@evil.example/x", "secret in its query"),
        ("https://siem.example/hook?next=https%253A%252F%252Fuser%253A\(nestedSecret)%2540collector.example%25", "secret in its query"),
        ("https://siem.example/ingest%252F\(pathSecret)%25", "secret in its path"),
        ("https://siem.example/hook?next=https%253A%252F%252Fcollector.example%252F\(pathSecret)%25", "secret in its query"),
        ("https://siem.example/ingest|\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%7C\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%257C\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook?q=ingest|\(pathSecret)", "secret in its query"),
        ("https://siem.example/hook?next=https://collector.example/ingest|\(pathSecret)", "secret in its query"),
        ("https://siem.example/ingest@\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%40\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%2540\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook?token=\(pathSecret)%", "secret in its query"),
        ("https://siem.example/hook?next=https://user:\(nestedSecret)@collector.example%", "secret in its query"),
        ("https://siem.example/:su&\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/:\(nestedSecret)%23@collector.example/hook", "secret in its path"),
        ("https://siem.example/:super%20\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/ingest%\(String(repeating: "25", count: 12))3B\(pathSecret)", "secret in its path"),
        ("https://siem.example/ingest%\(String(repeating: "25", count: 40))3B\(pathSecret)", "secret in its path"),
        ("https://siem.example/user:su%26\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:su%20\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:su%23\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:su%3F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=https://collector.example/user:su%26\(nestedSecret)@db.example/x", "secret in its query"),
        ("https://siem.example/hook?next=/:su&\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=user:su&\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/:su%5C\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/:su%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/ingest|t=ghp_1234567890abcdef", "secret in its path"),
        ("https://siem.example/ingest%257Ct=ghp_1234567890abcdef", "secret in its path"),
        ("https://siem.example/ingest%2540t=ghp_12345678", "secret in its path"),
        ("http://127.0.0.1/:\(nestedSecret)@collector.example", "secret in its path"),
        ("https://siem.example/user:su%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:su%5C\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/:%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/:%5C\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=user:su&\(nestedSecret)%2Fmore@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=/:%2Fsu&\(nestedSecret)@collector.example", "secret in its query"),
        ("http://127.0.0.1/:%2F\(nestedSecret)@collector.example", "secret in its path"),
        ("http://127.0.0.1/user:su%2F\(nestedSecret)@collector.example", "secret in its path"),
        ("https://siem.example/in+ghp_12345678", "secret in its path"),
        ("https://siem.example/hook?next=in+ghp_12345678", "secret in its query"),
        ("https://siem.example/ingest|t=%22ghp_1234567890abcdef", "secret in its path"),
        ("https://siem.example/ingest%E2%80%8B\(pathSecret)", "secret in its path"),
        ("https://siem.example/hook?token=%22\(pathSecret)%", "secret in its query"),
        ("https://siem.example/x_ghp_12345678", "secret in its path"),
        ("https://siem.example/x+ghp_12345678", "secret in its path"),
        ("https://siem.example/x-ghp_12345678", "secret in its path"),
        ("https://siem.example/hook?t=x_ghp_12345678", "secret in its query"),
        ("https://siem.example/user~:su&\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user+:su&\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=user~:su&\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/user:su/\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:su\\\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:%5C\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:/\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:\\\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=user:%2Fsu&\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/user~:/\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user+:%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user!:/\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user%3A%2F\(nestedSecret)%40collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=user:/su&\(nestedSecret)@collector.example", "secret in its query"),
        ("http://127.0.0.1/user:/\(nestedSecret)@collector.example", "secret in its path"),
        ("https://siem.example/user://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:\\/\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:/\\\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:%2F%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:%5C%5C\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:%2F%5C\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:%5C%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:%252F%252F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:/%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/user:/%5C\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=user://su&\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=user://su?\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=user:/%2Fsu&\(nestedSecret)@collector.example", "secret in its query"),
        ("http://127.0.0.1/user://\(nestedSecret)@collector.example", "secret in its path"),
        ("https://siem.example/user:/su?\(nestedSecret)@collector.example", "secret in its path"),
        ("http://127.0.0.1/user:/su?\(nestedSecret)@collector.example", "secret in its path"),
        ("https://siem.example/user:@\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("http://127.0.0.1/user:@\(nestedSecret)@collector.example", "secret in its path"),
        ("https://siem.example/http://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/https://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/wss://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/postgres://\(nestedSecret)@db.example/app", "secret in its path"),
        ("https://siem.example/HTTP://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/HTTPS://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/http:%2F%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/https:%2F%2F\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/%68%74%74%70://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/https:\\\\\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/https:\\\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("http://127.0.0.1/http://\(nestedSecret)@collector.example", "secret in its path"),
        ("http://127.0.0.1/https://\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/https://user:\(nestedSecret)@collector.example/hook", "secret in its path"),
        ("https://siem.example/hook?next=https://\(nestedSecret)@collector.example", "secret in its query"),
        ("https://siem.example/hook?next=https://\(nestedSecret)%40collector.example", "secret in its query"),
        ("https://\(nestedSecret)@collector.example/hook", "username or password"),
        ("https://\(nestedSecret)%40collector.example/hook", "secret in its host"),
        ("https://\(nestedSecret)%2540collector.example/hook", "secret in its host"),
        ("HTTPS://\(nestedSecret)%40collector.example/hook", "secret in its host"),
    ]
}
