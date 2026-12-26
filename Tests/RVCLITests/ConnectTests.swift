#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVHistory
import RVIsolation
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets
import RVIsolationCore

/// A console that answers rv connect's two endpoints from a script.
final class FakeConsole: @unchecked Sendable {
    let requests = Mutex<[(url: String, body: [String: String])]>([])
    let answers = Mutex<[DirectHTTP.Exchange]>([])
    let opened = Mutex<[URL]>([])
    let slept = Mutex<TimeInterval>(0)
    let output = Mutex<String>("")

    init(_ answers: [DirectHTTP.Exchange]) {
        self.answers.withLock { $0 = answers }
    }

    static func json(_ status: Int, _ object: [String: Any]) -> DirectHTTP.Exchange {
        .response(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    static let device = json(200, [
        "device_code": "rvdc_abcdefghijklmnopqrstuvwxyz", "user_code": "QX74KD",
        "verification_uri": "https://elsewhere.example.net/phish", "expires_in": 600, "interval": 5,
    ])
    static let pending = json(400, ["error": "authorization_pending"])
    static let granted = json(200, [
        "access_token": "rvc_secretsecretsecretsecretsecret", "token_type": "Bearer", "organization": "Acme", "device": "chris-mbp",
    ])

    func io(openWorks: Bool = true, animate: Bool = false) -> ConnectFlow.IO {
        ConnectFlow.IO(
            exchange: { request in
                let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }) ?? [:]
                self.requests.withLock { $0.append((request.url?.absoluteString ?? "", body)) }
                return self.answers.withLock { $0.isEmpty ? .failed("no more answers") : $0.removeFirst() }
            },
            openBrowser: { url in
                self.opened.withLock { $0.append(url) }
                return openWorks
            },
            sleep: { seconds in self.slept.withLock { $0 += seconds } },
            now: { Date(timeIntervalSince1970: 1_000_000 + self.slept.withLock { $0 }) },
            write: { text in self.output.withLock { $0 += text } },
            animate: animate)
    }
}

@Suite("rv connect")
struct ConnectTests {
    let console = try! ConnectRun.Console.parse("https://console.example.com/").get()

    @Test func consoleURLs() throws {
        let bare = try ConnectRun.Console.parse("console.example.com").get()
        #expect(bare.base.absoluteString == "https://console.example.com")
        #expect(bare.ingest.absoluteString == "https://console.example.com/api/v1/ingest")
        #expect(bare.shownPage == "console.example.com/connect")
        let based = try ConnectRun.Console.parse("https://example.com/console/").get()
        #expect(based.tokenEndpoint.absoluteString == "https://example.com/console/api/v1/connect/token")
        #expect(based.connectPage(code: "QX74KD").absoluteString == "https://example.com/console/connect?code=QX74KD")
        #expect(try ConnectRun.Console.parse("http://localhost:3000").get().ingest.absoluteString == "http://localhost:3000/api/v1/ingest")
        #expect((try? ConnectRun.Console.parse("http://console.example.com").get()) == nil)
        #expect((try? ConnectRun.Console.parse("https://user:pw@console.example.com").get()) == nil)
        #expect((try? ConnectRun.Console.parse("https://console.example.com/?a=1").get()) == nil)
    }

    @Test func consoleChoice() throws {
        let typed = try ConnectRun.Console.choose(typed: "https://a.example.com", environment: ["RV_CONSOLE_URL": "https://b.example.com"], previous: "https://c.example.com").get()
        #expect(typed.base.host == "a.example.com")
        // L2: the environment never moves a connected machine. It names the
        // console only when none is recorded, and a different one is refused.
        let variable = try ConnectRun.Console.choose(typed: nil, environment: ["RV_CONSOLE_URL": "https://b.example.com"], previous: nil).get()
        #expect(variable.base.host == "b.example.com")
        let same = try ConnectRun.Console.choose(typed: nil, environment: ["RV_CONSOLE_URL": "c.example.com/"], previous: "https://c.example.com").get()
        #expect(same.base.host == "c.example.com")
        guard case .failure(let moved) = ConnectRun.Console.choose(
            typed: nil, environment: ["RV_CONSOLE_URL": "https://b.example.com"], previous: "https://c.example.com")
        else {
            Issue.record("$RV_CONSOLE_URL moved a connected machine to another console")
            return
        }
        #expect(moved.message == "$RV_CONSOLE_URL names https://b.example.com, but this machine is connected to c.example.com; "
            + "to switch consoles, type it: rv connect https://b.example.com")
        let previous = try ConnectRun.Console.choose(typed: nil, environment: [:], previous: "https://c.example.com").get()
        #expect(previous.base.host == "c.example.com")
        let fallback = try ConnectRun.Console.choose(typed: nil, environment: ["RV_CONSOLE_URL": ""], previous: nil).get()
        #expect(fallback.base.absoluteString == ConnectRun.defaultConsole)
    }

    @Test func deviceNames() {
        #expect(ConnectRun.deviceName(hostName: "chris-mbp.local") == "chris-mbp")
        #expect(ConnectRun.deviceName(hostName: "build-07.ci.example.com") == "build-07.ci.example.com")
        #expect(ConnectRun.deviceName(hostName: "bad name") == nil)
        #expect(ConnectRun.deviceName(hostName: "-dash") == nil)
        #expect(ConnectRun.deviceName(hostName: "café") == nil)
    }

    @Test func answers() throws {
        let grant = try ConnectRun.deviceGrant(status: 200, body: Data(#"{"device_code":"rvdc_x","user_code":"QX74KD","expires_in":600,"interval":5}"#.utf8)).get()
        #expect(grant.shownCode == "QX7 · 4KD")
        // A user code that could carry terminal control text is refused.
        let escape = ConnectRun.deviceGrant(status: 200, body: Data(#"{"device_code":"rvdc_x","user_code":"\u001b[2J","expires_in":600}"#.utf8))
        #expect((try? escape.get()) == nil)
        let limited = ConnectRun.deviceGrant(status: 429, body: Data(#"{"error":"slow_down","error_description":"Too many connect codes"}"#.utf8))
        #expect(limited == .failure(CommandFailure("the console answered HTTP 429: Too many connect codes")))

        func poll(_ status: Int, _ body: String) -> ConnectRun.PollAnswer {
            ConnectRun.pollAnswer(status: status, body: Data(body.utf8), deviceName: "mbp")
        }
        #expect(poll(400, #"{"error":"authorization_pending"}"#) == .pending)
        #expect(poll(400, #"{"error":"slow_down","interval":10}"#) == .slowDown(10))
        #expect(poll(400, #"{"error":"access_denied"}"#) == .refused)
        #expect(poll(400, #"{"error":"expired_token"}"#) == .expired)
        #expect(poll(502, "<html>") == .failed("the console answered HTTP 502"))
        #expect(poll(200, #"{"access_token":"rvc_abc","organization":"Acme\u001b[31m"}"#)
            == .granted(ConnectRun.Grant(token: "rvc_abc", organization: "Acme\\u001b[31m", device: "mbp")))
        #expect(poll(200, #"{"access_token":"rvc_a\nb"}"#) == .failed("the console's answer has no usable token"))
    }

    /// The frame's first lines, the page rv opens, and the poll's pace.
    @Test func authorizeWaitsForTheConfirmation() throws {
        let fake = FakeConsole([FakeConsole.device, FakeConsole.pending, FakeConsole.json(400, ["error": "slow_down"]), FakeConsole.pending, FakeConsole.granted])
        let grant = try ConnectFlow.authorize(console: console, deviceName: "chris-mbp", io: fake.io()).get()
        #expect(grant == ConnectRun.Grant(token: "rvc_secretsecretsecretsecretsecret", organization: "Acme", device: "chris-mbp"))
        #expect(fake.output.withLock { $0 } == """
              Opening console.example.com/connect …

              Your code   QX7 · 4KD
              Waiting for you to confirm ●○○


            """)
        // rv opens its own console's page, never the URL the answer named.
        #expect(fake.opened.withLock { $0 } == [URL(string: "https://console.example.com/connect?code=QX74KD")!])
        let requests = fake.requests.withLock { $0 }
        #expect(requests.first?.url == "https://console.example.com/api/v1/connect/device")
        #expect(requests.first?.body["device_name"] == "chris-mbp")
        #expect(requests.dropFirst().allSatisfy { $0.url == "https://console.example.com/api/v1/connect/token" })
        #expect(requests.last?.body["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code")
        #expect(requests.last?.body["device_code"] == "rvdc_abcdefghijklmnopqrstuvwxyz")
        // 5 + 5, then slow_down adds 5: 10 + 10.
        #expect(fake.slept.withLock { $0 } == 30)
    }

    @Test func authorizeAnimatesOnATerminal() throws {
        let fake = FakeConsole([FakeConsole.device, FakeConsole.granted])
        _ = try ConnectFlow.authorize(console: console, deviceName: "chris-mbp", io: fake.io(animate: true)).get()
        let output = fake.output.withLock { $0 }
        #expect(output.contains("\r  Waiting for you to confirm ○●○"))
        #expect(output.hasSuffix("○○●\n\n"))
    }

    @Test func authorizeWithoutABrowserNamesThePage() throws {
        let fake = FakeConsole([FakeConsole.device, FakeConsole.granted])
        _ = try ConnectFlow.authorize(console: console, deviceName: "chris-mbp", io: fake.io(openWorks: false)).get()
        #expect(fake.output.withLock { $0 }.contains("  Open https://console.example.com/connect?code=QX74KD in your browser.\n"))
    }

    @Test func authorizeStopsOnRefusalExpiryAndAnUnreachableConsole() {
        let refused = FakeConsole([FakeConsole.device, FakeConsole.json(400, ["error": "access_denied"])])
        #expect(ConnectFlow.authorize(console: console, deviceName: "m", io: refused.io()) == .failure(CommandFailure(ConnectRun.Text.refused)))

        let short = FakeConsole.json(200, ["device_code": "rvdc_abcdefghijklmnopqrstuvwxyz", "user_code": "QX74KD", "expires_in": 30, "interval": 5])
        let expired = FakeConsole([short] + Array(repeating: FakeConsole.pending, count: 10))
        #expect(ConnectFlow.authorize(console: console, deviceName: "m", io: expired.io()) == .failure(CommandFailure(ConnectRun.Text.expired)))

        let gone = FakeConsole([])
        #expect(ConnectFlow.authorize(console: console, deviceName: "m", io: gone.io())
            == .failure(CommandFailure("could not reach console.example.com: no more answers")))
    }

    private func plan(home: URL) -> AuditForwardInstall.Plan {
        AuditForwardInstall.Plan(
            home: home, rvExecutable: "/usr/local/bin/rv", userID: 501, userName: "chris",
            forwardArguments: ConnectFlow.forwardArguments(console))
    }

    private func steps(
        stored: Result<Void, CommandFailure> = .success(()), sent: Result<String, CommandFailure> = .success("ok"), recorded: Bool = true,
        schedule: Result<ConnectFlow.Schedule, CommandFailure> = .success(.installed)
    ) -> ConnectFlow.Steps {
        ConnectFlow.Steps(
            storeToken: { _ in stored }, record: { _ in recorded }, forwardOnce: { _ in sent }, schedule: { _ in schedule },
            now: { Date(timeIntervalSince1970: 0) })
    }

    @Test func completePrintsTheFrame() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let grant = ConnectRun.Grant(token: "rvc_x", organization: "Acme", device: "chris-mbp")
        let done = ConnectFlow.complete(
            grant: grant, console: console, plan: plan(home: fixture.directory), secrets: fixture.environment(), steps: steps())
        #expect(done.failed == false)
        #expect(done.text == """
              ✓ Connected to Acme as chris-mbp
              ● events flowing, every 5 min

              > rv connect status   last sent, lag, errors

            """)

        let linux = ConnectFlow.complete(
            grant: grant, console: console, plan: plan(home: fixture.directory), secrets: fixture.environment(),
            steps: steps(schedule: .success(.crontab("*/5 * * * * '/usr/local/bin/rv' 'audit' 'forward'"))))
        #expect(linux.text.contains("  ● events sent; to send every 5 min, add this line with crontab -e:\n    */5 * * * * '/usr/local/bin/rv'"))

        let untilLogout = ConnectFlow.complete(
            grant: grant, console: console, plan: plan(home: fixture.directory), secrets: fixture.environment(),
            steps: steps(schedule: .success(.installedUntilLogout)))
        #expect(untilLogout.text.contains(
            "  ● events flowing, every 5 min\n    until you log out; to keep sending then too, run loginctl enable-linger\n"))

        let failedSend = ConnectFlow.complete(
            grant: grant, console: console, plan: plan(home: fixture.directory), secrets: fixture.environment(),
            steps: steps(sent: .failure("sent 0 events, then HTTP 401; the cursor is kept, rerun to retry")))
        #expect(failedSend.failed == false)
        #expect(failedSend.text.contains("  ✕ first send failed: sent 0 events, then HTTP 401"))

        let notRecorded = ConnectFlow.complete(
            grant: grant, console: console, plan: plan(home: fixture.directory), secrets: fixture.environment(),
            steps: steps(recorded: false))
        #expect(notRecorded.failed)
        #expect(notRecorded.text.contains("  ✕ could not save which console this is"))

        let notKept = ConnectFlow.complete(
            grant: grant, console: console, plan: plan(home: fixture.directory), secrets: fixture.environment(),
            steps: steps(stored: .failure("the Keychain refused")))
        #expect(notKept == (text: "  ✕ could not keep the token: the Keychain refused\n", failed: true))
    }

    /// The real store, forward and status pieces against a fake keychain and receiver.
    @Test func tokenIsStoredResolvedIntoTheHeaderAndReported() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let secrets = fixture.environment()
        try ConnectFlow.storeToken(Data("rvc_first".utf8), secrets: secrets).get()
        // Connecting again replaces the value and keeps the definition.
        try ConnectFlow.storeToken(Data("rvc_second".utf8), secrets: secrets).get()
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/RV_CONSOLE_TOKEN"] } == Data("rvc_second".utf8))
        let definition = try #require(try SecretsRun.configuration(secrets).get().secret(named: "RV_CONSOLE_TOKEN"))
        #expect(definition.delivery == .environment)

        for index in 0..<3 {
            _ = AuditLog.append(
                AuditEvent(time: Date(timeIntervalSince1970: TimeInterval(1_000 + index)), kind: .mcpCall, decision: .allowed,
                    subject: "s/tool\(index)", source: "mcp-gateway"),
                configDirectory: fixture.directory)
        }
        let headers = Mutex<[String: String]>([:])
        let bodies = Mutex<[Data]>([])
        let transport = AuditForwardTransport { _, sent, body in
            headers.withLock { $0 = sent }
            bodies.withLock { $0.append(body) }
            return .success(200)
        }
        let sent = ConnectFlow.forwardOnce(
            ingest: console.ingest, configDirectory: fixture.directory, secrets: secrets, hostName: "chris-mbp", transport: transport)
        // The three calls, and what storing RV_CONSOLE_TOKEN wrote: its
        // definition, then its new value.
        #expect(sent == .success("forwarded 5 events in 1 batch to https://console.example.com/api/v1/ingest\n"))
        #expect(headers.withLock { $0 } == ["Authorization": "Bearer rvc_second"])
        #expect(bodies.withLock { $0 }.allSatisfy { String(decoding: $0, as: UTF8.self).contains("rvc_") == false })

        let connection = ConsoleConnection(
            console: console.base.absoluteString, ingest: console.ingest.absoluteString, organization: "Acme", device: "chris-mbp",
            connectedAt: Date(), tokenSecret: ConnectRun.tokenSecret)
        #expect(connection.save(fixture.directory))
        let report = ConnectStatusReport.read(configDirectory: fixture.directory, scheduled: true)
        let lastSent = try #require(report.destinations.first?.status?.lastSentAt)
        #expect(report.text(now: lastSent.addingTimeInterval(180)) == """
            ◆ Connected to Acme as chris-mbp · console.example.com
              ✓ last sent 3 min ago (5 events)
              ✓ lag none, nothing waiting
              ✓ no errors

            """)
        // Nothing rv connect keeps outside the secret store holds the token.
        let state = AuditForwardRun.stateDirectory(fixture.directory)
        for name in try FileManager.default.contentsOfDirectory(atPath: state.path) {
            let text = (try? String(contentsOf: state.appendingPathComponent(name), encoding: .utf8)) ?? ""
            #expect(text.contains("rvc_second") == false, "\(name)")
        }
    }

    @Test func statusShowsLagErrorsAndAMissingSchedule() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let now = Date(timeIntervalSince1970: 2_000_000)
        let connection = ConsoleConnection(
            console: "https://console.example.com", ingest: console.ingest.absoluteString, organization: "Acme", device: "chris-mbp",
            connectedAt: now, tokenSecret: ConnectRun.tokenSecret)
        #expect(connection.save(fixture.directory))
        for index in 0..<2 {
            _ = AuditLog.append(
                AuditEvent(time: now.addingTimeInterval(TimeInterval(-3_600 + index)), kind: .mcpCall, decision: .allowed,
                    subject: "s/t\(index)", source: "mcp-gateway"),
                configDirectory: fixture.directory)
        }
        AuditForwardRun.recordFailure(
            "header secret RV_CONSOLE_TOKEN: not found", destination: console.ingest, configDirectory: fixture.directory,
            now: now.addingTimeInterval(-240))
        let report = ConnectStatusReport.read(configDirectory: fixture.directory, scheduled: false)
        #expect(report.text(now: now) == """
            ◆ Connected to Acme as chris-mbp · console.example.com
              last sent never; last checked 4 min ago
              ✕ lag 2 events waiting, oldest 1 h ago
              ✕ last error 4 min ago: header secret RV_CONSOLE_TOKEN: not found
              ✕ not scheduled: the forward LaunchAgent is missing
              > rv connect   sign this machine in again

            """)
        #expect(report.robot.destinations.first?.waiting == 2)

        let empty = try SecretsCLIFixture()
        defer { empty.tearDown() }
        #expect(ConnectStatusReport.read(configDirectory: empty.directory, scheduled: nil).text(now: now) == """
            ◆ Not connected to a console
              > rv connect   link this machine with a code

            """)
    }

    @Test func schedulingReusesAuditForwardInstall() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let plan = plan(home: fixture.directory)
        final class Launchctl: LaunchctlApplying, @unchecked Sendable {
            var calls: [String] = []
            func bootstrap(domain: String, plist: URL) throws { calls.append("bootstrap \(domain) \(plist.lastPathComponent)") }
            func bootout(domain: String, label: String) throws { calls.append("bootout \(domain)/\(label)") }
        }
        let launchctl = Launchctl()
        #expect(ConnectFlow.installAgent(plan, launchctl: launchctl) == .success(.installed))
        #expect(launchctl.calls == ["bootout gui/501/dev.rv.audit-forward", "bootstrap gui/501 dev.rv.audit-forward.plist"])
        let plist = try Data(contentsOf: plan.agentURL)
        let object = try #require(try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        #expect(object["ProgramArguments"] as? [String] == [
            "/usr/local/bin/rv", "audit", "forward", "--to", "https://console.example.com/api/v1/ingest",
            "--header", "Authorization=Bearer ${secret:RV_CONSOLE_TOKEN}",
        ])
        // The same console again is not a conflict; another destination is.
        #expect(ConnectFlow.agentConflict(plist: plist, ingest: console.ingest) == nil)
        let other = try ConnectRun.Console.parse("https://siem.example.com").get()
        #expect(ConnectFlow.agentConflict(plist: plist, ingest: other.ingest) == "https://console.example.com/api/v1/ingest")
        #expect(ConnectFlow.precheck(console: other, home: fixture.directory, secrets: fixture.environment())?.message
            .hasPrefix("rv audit forward --install already sends this machine's audit trail to https://console.example.com/api/v1/ingest") == true)
        #expect(ConnectFlow.precheck(console: console, home: fixture.directory, secrets: fixture.environment()) == nil)
    }

    @Test func schedulingOnLinuxIsAUserTimer() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let plan = plan(home: fixture.directory)
        let systemctl = RecordingSystemctl()
        #expect(ConnectFlow.installTimer(plan, systemctl: systemctl, lingers: { _ in true }) == .success(.installed))
        #expect(ConnectFlow.installTimer(plan, systemctl: systemctl, lingers: { _ in false }) == .success(.installedUntilLogout))
        #expect(systemctl.enabled == [AuditForwardInstall.timerUnit, AuditForwardInstall.timerUnit])

        // The same console again is not a conflict; another destination is.
        #expect(ConnectFlow.precheck(console: console, home: fixture.directory, secrets: fixture.environment()) == nil)
        let other = try ConnectRun.Console.parse("https://siem.example.com").get()
        let refused = try #require(ConnectFlow.precheck(console: other, home: fixture.directory, secrets: fixture.environment()))
        #expect(refused.message.hasPrefix(
            "rv audit forward --install already sends this machine's audit trail to https://console.example.com/api/v1/ingest"))
        #expect(refused.message.contains("systemctl --user disable --now dev.rv.audit-forward.timer"))

        #expect(ConnectFlow.installTimer(plan, systemctl: RecordingSystemctl(reachable: false)) == .success(.crontab(
            "*/5 * * * * '/usr/local/bin/rv' 'audit' 'forward' '--to' 'https://console.example.com/api/v1/ingest' '--header' 'Authorization=Bearer ${secret:RV_CONSOLE_TOKEN}'")))
    }

    @Test func parserAndAlias() throws {
        #expect(try RV.parseAsRoot(["connect", "status"]) is ConnectStatusCommand)
        let connect = try #require(try RV.parseAsRoot(["connect", "https://console.example.com"]) as? ConnectLink)
        #expect(connect.console == "https://console.example.com")
        #expect(try RV.parseAsRoot(["connect"]) is ConnectLink)
        #expect(CommandAlias.expanded(["audit", "forward", "status", "--json"]) == ["connect", "status", "--json"])
        // main.swift parses the expanded words: the alias lands on `rv connect status`.
        #expect(try RV.parseAsRoot(CommandAlias.expanded(["audit", "forward", "status"])) is ConnectStatusCommand)
        // `rv audit forward` itself is unchanged.
        #expect(CommandAlias.expanded(["audit", "forward", "--to", "https://x.example.com"]) == ["audit", "forward", "--to", "https://x.example.com"])
    }
}
