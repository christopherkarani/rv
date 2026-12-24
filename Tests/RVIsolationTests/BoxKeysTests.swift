#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPolicy
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// A box starts with the keys its project lists, can ask for one it lacks,
/// and gets it while its agent works (approved page, 21 Dec 2026).
@Suite("Keys in a box")
struct BoxKeysTests {
    private static let resolver = SecretResolver { source in
        guard case .keychain(_, let account) = source, account != "LOCKED_KEY" else { return .failure(.providerUnavailable("locked")) }
        return SecretValue("real-value-of-\(account)").map(Result.success) ?? .failure(.notFound("none"))
    }

    private static func key(_ name: String, _ upstream: String, base: String) -> String {
        #"{"name":"\#(name)","source":{"keychain":{"service":"rv.secrets","account":"\#(name)"}},"#
            + #""delivery":{"gateway":{"upstream":"\#(upstream)","baseURLEnv":"\#(base)"}}}"#
    }

    private static let stripe = key("STRIPE_SECRET_KEY", "https://api.stripe.com", base: "STRIPE_BASE_URL")
    private static let resend = key("RESEND_API_KEY", "https://api.resend.com", base: "RESEND_BASE_URL")
    private static let openAI = key("OPENAI_API_KEY", "https://api.openai.com/v1", base: "OPENAI_BASE_URL")
    private static func json(_ keys: String...) -> String { #"{"version":1,"secrets":[\#(keys.joined(separator: ","))]}"# }

    private final class Said: Sendable { let lines = Mutex<[String]>([]) }

    /// A project folder and the broker rv runs its box with.
    private final class Box {
        let fixture: SecretsFixture
        let project: URL
        let broker: SecretLaunchBroker
        let said = Said()

        init(_ json: String, schema: String? = nil) throws {
            fixture = try SecretsFixture(json)
            project = fixture.directory.appendingPathComponent("home/shop", isDirectory: true)
            try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
            if let schema {
                try Data("# @defaultSensitive=true\n# ---\n\(schema)".utf8).write(to: project.appendingPathComponent(ProjectKeys.fileName))
            }
            broker = SecretLaunchBroker(
                configDirectory: fixture.directory, resolver: BoxKeysTests.resolver, transport: RecordingUpstream().transport, workspace: "W1")
        }

        deinit {
            broker.stop()
            fixture.tearDown()
        }

        var home: String { fixture.directory.appendingPathComponent("home").path }

        func lease(_ agent: BoxAgentLogin = .claude, taken: Set<String> = []) -> (lease: SecretLease, choice: BoxProjectKeys.Choice) {
            broker.leaseProjectKeys(project: project.path, home: home, agent: agent, taken: taken)
        }

        /// The desk of a run that just started, its stage folder beside the project.
        func desk(_ agent: BoxAgentLogin = .claude, masked: BoxCopySecretMask.Manifest = .init()) throws -> (desk: BoxKeyDesk, folder: String) {
            let (lease, choice) = lease(agent)
            let desk = BoxKeyDesk(BoxKeyDesk.Setup(
                project: project.path, agent: agent, configDirectory: fixture.directory, choice: choice,
                port: try #require(broker.startedGatewayPort()), lease: lease, masked: masked,
                notify: { [said] text in said.lines.withLock { $0.append(text) } }))
            let folder = fixture.directory.appendingPathComponent("stage-\(UUID().uuidString)").path
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            desk.staged(in: folder)
            let broker = broker, path = project.path
            desk.open(ended: { false }) { name in try? broker.lease(names: [name], agent: agent.rawValue, project: path).get() }
            return (desk, folder)
        }

        func keep(_ json: String) throws {
            let file = SecretsConfiguration.fileURL(configDirectory: fixture.directory)
            try Data(json.utf8).write(to: file)
            chmod(file.path, 0o600)
        }
    }

    // MARK: Which keys

    @Test func aProjectWithAListGetsOnlyWhatItLists() throws {
        let box = try Box(Self.json(Self.stripe, Self.openAI), schema: "STRIPE_SECRET_KEY=\nRESEND_API_KEY=\n")
        let (lease, choice) = box.lease()
        #expect(choice.names == ["STRIPE_SECRET_KEY"])
        #expect(choice.missing == ["RESEND_API_KEY"])
        #expect(Set(lease.environment.map(\.name)) == ["STRIPE_SECRET_KEY", "STRIPE_BASE_URL"])
        #expect(lease.environment.contains { $0.value.contains("real-value") } == false)
    }

    @Test func aProjectWithNoListGetsEveryKeyButTheAgentsOwn() throws {
        let box = try Box(Self.json(Self.stripe, Self.openAI, Self.key("STRIPE_SECRET_KEY__live", "https://api.stripe.com", base: "STRIPE_LIVE_BASE_URL")))
        #expect(box.lease(.claude).choice.names == ["STRIPE_SECRET_KEY", "OPENAI_API_KEY"])
        // Codex signs in its own way: its provider's key would replace that.
        #expect(box.lease(.codex).choice.names == ["STRIPE_SECRET_KEY"])
        // The project's own files, or the launch, already set it.
        #expect(box.lease(taken: ["OPENAI_BASE_URL"]).choice.names == ["STRIPE_SECRET_KEY"])
    }

    @Test func aKeyThatCantBeReadIsLeftOutAndTheBoxStillStarts() throws {
        let box = try Box(Self.json(Self.stripe, Self.key("LOCKED_KEY", "https://api.example.com", base: "LOCKED_BASE_URL")))
        let (lease, choice) = box.lease()
        #expect(choice.names == ["STRIPE_SECRET_KEY"])
        #expect(lease.placeholders.count == 1)
    }

    @Test func theProjectsOwnFilesSpeakForTheirKeys() {
        let manifest = BoxCopySecretMask.mask(
            files: [(path: ".env", text: "STRIPE_SECRET_KEY=" + "sk_test_" + String(repeating: "4eC39HqLyjWDar", count: 2) + "\n")],
            mint: BoxMaskMint.standard).manifest
        #expect(manifest.variables.contains("STRIPE_SECRET_KEY"))
    }

    // MARK: Asking

    @Test func askingForAMissingKeyTellsItsUserOnceAndTheAgentCarriesOn() throws {
        let box = try Box(Self.json(Self.openAI), schema: "STRIPE_SECRET_KEY=\n")
        let desk = try box.desk().desk
        defer { desk.close() }
        #expect(desk.need("STRIPE_SECRET_KEY", why: "to run the\nwebhook test.") == .told)
        #expect(desk.need("STRIPE_SECRET_KEY", why: "again") == .told)
        #expect(box.said.lines.withLock { $0 } == ["claude in shop needs your Stripe key: to run the webhook test. Add it: rv keys add stripe"])
        let ask = try #require(KeyProjects.load(box.fixture.directory)?.projects[box.project.path]?.asks.first)
        #expect(ask.name == "STRIPE_SECRET_KEY")
        #expect(ask.agent == "claude")
        #expect(ask.why == "to run the webhook test")
        #expect(desk.need("not a name", why: nil) == .notAName)
    }

    @Test func aKeyKeptWhileTheAgentWorksArrivesWithoutARestart() throws {
        let box = try Box(Self.json(Self.openAI), schema: "STRIPE_SECRET_KEY=\n")
        let (desk, folder) = try box.desk()
        defer { desk.close() }
        #expect(FileManager.default.fileExists(atPath: "\(folder)/keys.sh") == false)
        try box.keep(Self.json(Self.openAI, Self.stripe))
        desk.look()
        let shell = try String(contentsOfFile: "\(folder)/keys.sh", encoding: .utf8)
        #expect(shell.contains("export STRIPE_SECRET_KEY='rvph_"), "\(shell)")
        #expect(shell.contains("export STRIPE_BASE_URL='http://127.0.0.1:"))
        #expect(shell.contains("real-value") == false)
        let sites = try String(contentsOfFile: "\(folder)/sites.json", encoding: .utf8)
        #expect(sites.contains(#""site":"api.stripe.com""#))
        #expect(sites.contains("real-value") == false)
        guard case .ready(let lines) = desk.need("STRIPE_SECRET_KEY", why: nil) else {
            Issue.record("it is here")
            return
        }
        #expect(lines.count == 2)
        // One the project does not list never comes on its own.
        #expect(shell.contains("OPENAI_API_KEY") == false)
        #expect(desk.need("OPENAI_API_KEY", why: nil) == .unlisted)
    }

    @Test func aKeyAskedForAndThenAddedArrivesEvenUnlisted() throws {
        let box = try Box(Self.json(Self.openAI), schema: "OPENAI_API_KEY=\n")
        let (desk, folder) = try box.desk()
        defer { desk.close() }
        #expect(desk.need("RESEND_API_KEY", why: "to send the receipt") == .told)
        try box.keep(Self.json(Self.openAI, Self.resend))
        desk.look()
        #expect(try String(contentsOfFile: "\(folder)/keys.sh", encoding: .utf8).contains("RESEND_API_KEY"))
        guard case .ready = desk.need("RESEND_API_KEY", why: nil) else {
            Issue.record("it is here")
            return
        }
    }

    @Test func aClosedDeskGivesNothing() throws {
        let box = try Box(Self.json(Self.openAI), schema: "STRIPE_SECRET_KEY=\n")
        let (desk, folder) = try box.desk()
        desk.close()
        try box.keep(Self.json(Self.openAI, Self.stripe))
        desk.look()
        #expect(FileManager.default.fileExists(atPath: "\(folder)/keys.sh") == false)
        #expect(desk.need("STRIPE_SECRET_KEY", why: nil) == .ownersOnly)
    }

    @Test func bashReadsArrivalsAndKeepsWhatACommandSetItself() throws {
        let text = BoxKeyDesk.shell([("A_KEY", "it's"), ("B_KEY", "new")])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rv-keys-\(UUID().uuidString).sh")
        try Data(text.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "printf '%s|%s' \"$A_KEY\" \"$B_KEY\""]
        process.environment = ["PATH": "/usr/bin:/bin", "BASH_ENV": file.path, "B_KEY": "mine"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "it's|mine")
    }

    // MARK: As an MCP server

    private func reply(_ desk: BoxKeyDesk, _ message: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: try #require(desk.answer(Data(message.utf8))))
    }

    @Test func theAgentSeesOneToolAndHearsWhatArrived() throws {
        let box = try Box(Self.json(Self.openAI), schema: "STRIPE_SECRET_KEY=\n")
        let desk = try box.desk().desk
        defer { desk.close() }
        let hello = try reply(desk, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        #expect(hello["result"]?["serverInfo"]?["name"] == .string("rv-keys"))
        guard case .string(let words)? = hello["result"]?["instructions"] else {
            Issue.record("no instructions")
            return
        }
        #expect(words.contains("Listed by this project and not here yet: STRIPE_SECRET_KEY."))
        #expect(desk.answer(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) == nil)

        // A connected agent is told when the key comes.
        var pair: [Int32] = [0, 0]
        #if canImport(Glibc)
        let kind = Int32(SOCK_STREAM.rawValue)
        #else
        let kind = SOCK_STREAM
        #endif
        #expect(socketpair(AF_UNIX, kind, 0, &pair) == 0)
        let (mine, theirs) = (pair[0], pair[1])
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            desk.serve(theirs)
            close(theirs)
            done.signal()
        }
        #expect(GatewaySocket.writeAll(mine, Array("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n".utf8)))
        #expect(line(mine).contains("need_key"))
        try box.keep(Self.json(Self.openAI, Self.stripe))
        desk.look()
        #expect(line(mine).contains("notifications/tools/list_changed"))
        close(mine)
        #expect(done.wait(timeout: .now() + 5) == .success)

        let tools = try reply(desk, #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        guard case .array(let list)? = tools["result"]?["tools"], case .string(let described)? = list.first?["description"] else {
            Issue.record("no tool")
            return
        }
        #expect(list.count == 1)
        #expect(described.contains("Arrived since you started: STRIPE_SECRET_KEY."))
        let call = #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"need_key","arguments":{"name":"STRIPE_SECRET_KEY","why":"x"}}}"#
        guard case .array(let content)? = try reply(desk, call)["result"]?["content"], case .string(let text)? = content.first?["text"] else {
            Issue.record("no answer")
            return
        }
        #expect(text.hasPrefix("STRIPE_SECRET_KEY is here."))
        #expect(text.contains("real-value") == false)
    }

    private func line(_ fd: Int32) -> String {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while read(fd, &byte, 1) == 1, byte != UInt8(ascii: "\n") { bytes.append(byte) }
        return String(decoding: bytes, as: UTF8.self)
    }

    @Test func eachLaunchHasADeskOfItsOwnAndTheLastEntryServesTheRest() throws {
        let one = BoxMCPBridge.Endpoint(port: 1, token: "t", servers: ["wax", "keys", "rv"], desk: "aa")
        #expect(BoxMCPBridge.standInArguments("keys", one).last == "keys.aa")
        #expect(BoxMCPBridge.standInArguments("wax", one).last == "wax")
        // A server of the user's own called `keys` keeps its name.
        #expect(BoxMCPBridge.standInArguments("keys", .init(port: 1, token: "t", servers: ["keys"])).last == "keys")
        #expect(BoxMCPBridge.serveWords("wax", beside: ["wax", "keys", "rv"]) == ["--server", "wax"])
        #expect(BoxMCPBridge.serveWords("rv", beside: ["linear", "keys", "wax", "rv"])
            == ["--except", "linear", "--except", "wax", "--except", "rv"])
        #expect(BoxKeyDesk.shellEnvironment(token: "ab").value == "/run/rv/home-stage/ab/keys.sh")
    }

    // MARK: Libraries that go around rv

    #if os(Linux)
    @Test(.enabled(if: ["/usr/bin/python3", "/usr/bin/openssl"].allSatisfy(FileManager.default.isExecutableFile)))
    func theBoxAnswersForASiteAndSendsItsCallsToRv() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-sites-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        for folder in ["etc/ssl/certs", "run", "stages/a"] {
            try FileManager.default.createDirectory(atPath: "\(root)/\(folder)", withIntermediateDirectories: true)
        }
        try Data("".utf8).write(to: URL(fileURLWithPath: "\(root)/etc/ssl/certs/ca-certificates.crt"))
        try Data("127.0.0.1 localhost\n".utf8).write(to: URL(fileURLWithPath: "\(root)/etc/hosts"))
        // Plays rv's gateway, starts the box's process, then calls the site
        // twice: with this box's stand-in, and with a key rv never gave it.
        let driver = #"""
            import http.server, json, os, socket, ssl, subprocess, sys, threading
            root, script = sys.argv[1], sys.argv[2]
            seen = []
            class Gateway(http.server.BaseHTTPRequestHandler):
                def do_POST(self):
                    seen.append([self.path, self.headers["Authorization"], self.rfile.read(int(self.headers["Content-Length"])).decode()])
                    self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
                def log_message(self, *a): pass
            gateway = http.server.HTTPServer(("127.0.0.1", 0), Gateway)
            threading.Thread(target=gateway.serve_forever, daemon=True).start()
            with open(root + "/stages/a/sites.json", "w") as f:
                json.dump({"port": gateway.server_port, "keys": [
                    {"site": "api.stripe.com", "name": "STRIPE_SECRET_KEY", "base": "", "standIn": "rvph_one"}]}, f)
            spare = socket.socket(); spare.bind(("127.0.0.1", 0)); port = spare.getsockname()[1]; spare.close()
            box = subprocess.Popen(["/usr/bin/python3", "-I", "-c", script, root + "/stages", str(port), "api.stripe.com", "api.twilio.com"],
                                   stdout=subprocess.PIPE, env={"PATH": "/usr/bin:/bin", "RV_BOX_ROOT": root})
            try:
                assert box.stdout.readline() == b"ready\n"
                trust = ssl.create_default_context(cafile=root + "/etc/ssl/certs/ca-certificates.crt")
                def call(key):
                    raw = socket.create_connection(("127.0.0.1", port), timeout=10)
                    with trust.wrap_socket(raw, server_hostname="api.stripe.com") as s:
                        s.sendall(("POST /v1/charges HTTP/1.1\r\nHost: api.stripe.com\r\nAuthorization: Bearer %s\r\nContent-Length: 3\r\n\r\na=1" % key).encode())
                        got = b""
                        while True:
                            data = s.recv(65536)
                            if not data: return got.split(b"\r\n")[0].decode()
                            got += data
                answers = [call("rvph_one"), call("sk_other")]
            finally:
                box.kill()
            print(json.dumps({"answers": [a.split(" ")[1] for a in answers], "seen": seen,
                              "caKey": os.path.exists(root + "/run/rv-sites/ca.key"),
                              "hosts": open(root + "/etc/hosts").read()}))
            """#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", driver, root, BoxLocalCertificate.script]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let result = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(result["answers"] == .array([.string("200"), .string("401")]))
        #expect(result["seen"] == .array([.array([.string("/s/STRIPE_SECRET_KEY/v1/charges"), .string("Bearer rvph_one"), .string("a=1")])]))
        #expect(result["caKey"] == .bool(false), "nobody can sign with it again")
        #expect(result["hosts"] == .string("127.0.0.1 localhost\n127.0.0.1 api.stripe.com api.twilio.com\n"))
    }
    #endif

    // MARK: The Mac cage

    @Test func theCageKnowsItsAgentAndNothingElse() throws {
        func agent(_ executable: String, _ arguments: [String] = []) throws -> BoxAgentLogin? {
            let command = try #require(IsolatedCommand(executable: executable, arguments: arguments))
            let workspace = "/Users/me/shop"
            let folder = try #require(WorkingDirectory(validating: workspace))
            return cagedAgent(try #require(IsolatedLaunchRequest(
                plan: compileContainedPlan(workspace: folder).isolationPlan(), command: command,
                launch: .seatbelt(SeatbeltProfile(source: "x", workspacePath: workspace).denyingWorkspaceControlPaths()))))
        }
        #expect(try agent("/opt/homebrew/bin/claude") == .claude)
        #expect(try agent("/usr/bin/env", ["codex"]) == .codex)
        #expect(try agent("/bin/sh", ["-c", "claude"]) == nil)
    }

    @Test func aLateKeyReachesTheCagesShells() throws {
        let box = try Box(Self.json(Self.openAI), schema: "STRIPE_SECRET_KEY=\n")
        let desk = try box.desk().desk
        defer { desk.close() }
        let cage = box.fixture.directory.appendingPathComponent("cage").path
        try FileManager.default.createDirectory(atPath: cage, withIntermediateDirectories: true)
        let entries = BoxAgentLaunchStaging.stageCage(
            agent: .claude, lease: [], boxHome: cage, workspace: box.project.path, keys: desk, hostHome: box.home)
        let arrivals = "\(cage)/.rv-keys/keys.sh"
        #expect(entries == ["BASH_ENV=\(arrivals)"])
        #expect(try String(contentsOfFile: "\(cage)/.zshenv", encoding: .utf8) == "[ -r '\(arrivals)' ] && . '\(arrivals)'\n")
        // The cage answers for no site: that file is the VM's.
        #expect(FileManager.default.fileExists(atPath: "\(cage)/.rv-keys/\(BoxLocalCertificate.fileName)") == false)

        _ = desk.need("STRIPE_SECRET_KEY", why: "x")
        try box.keep(Self.json(Self.openAI, Self.stripe))
        desk.look()
        let text = try String(contentsOfFile: arrivals, encoding: .utf8)
        #expect(text.contains("export STRIPE_SECRET_KEY='"))
        #expect(text.contains("real-value") == false)
    }

    @Test func anAgentCannotPointALateKeyElsewhere() throws {
        let box = try Box(Self.json(Self.openAI), schema: "STRIPE_SECRET_KEY=\n")
        let (desk, folder) = try box.desk()
        defer { desk.close() }
        let elsewhere = box.fixture.directory.appendingPathComponent("elsewhere").path
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        // The agent moves the folder away and leaves a link in its place.
        try FileManager.default.moveItem(atPath: folder, toPath: folder + ".moved")
        try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: elsewhere)
        _ = desk.need("STRIPE_SECRET_KEY", why: "x")
        try box.keep(Self.json(Self.openAI, Self.stripe))
        desk.look()
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
        #expect(FileManager.default.fileExists(atPath: "\(folder).moved/keys.sh"))
    }

    @Test func claudeInTheCageHasTheKeysServerBesideItsOwn() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"docs":{"type":"http","url":"https://docs.example.com/mcp"}}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude.json"))
        let endpoint = BoxMCPBridge.Endpoint(port: 4242, token: "t", servers: ["keys"], desk: "d1")
        func servers(_ wall: String) throws -> Set<String> {
            let plan = try #require(BoxAgentLaunchStaging.launchPlan(
                agent: .claude, lease: [], workspace: "/w", projectPathInBox: "/w", hostHome: home.path, now: Date(),
                mcpBridge: endpoint, wall: wall))
            let file = try #require(plan.home.file(".claude.json"))
            let state = try #require(try JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
            return Set((state["mcpServers"] as? [String: Any] ?? [:]).keys)
        }
        #expect(try servers("cage") == ["docs", "keys"])
        // The VM's Claude reads them from the file its command names.
        #expect(try servers("linux") == ["docs"])
    }
}
