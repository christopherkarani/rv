import Foundation
import RVHistory
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI
@testable import RVSecrets

/// `rv keys` (v6b "Every key, at a glance"): health from the calls the
/// gateway logged, never from a separate check, and never a value.
@Suite("rv keys")
struct KeysGlanceTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func gateway(_ name: String, _ upstream: String, allow: [GatewayAllowance] = [], expires: Date? = nil)
        -> SecretDefinition
    {
        SecretDefinition(
            name: name, source: .keychain(service: SecretKeychain.service, account: name),
            delivery: .gateway(SecretGatewayBinding(upstream: URL(string: upstream)!, baseURLEnv: "\(name)_BASE_URL", allow: allow)),
            expires: expires)
    }

    static func staged(_ name: String, runtime: String, agent: String? = nil, command: String? = nil, at: TimeInterval)
        -> AuditEvent
    {
        AuditEvent(
            time: now.addingTimeInterval(-at), kind: .secretUse, decision: .info, subject: name, runtime: runtime,
            agent: agent, source: "secret-broker",
            detail: ["event": "staged"].merging(command.map { ["command": $0] } ?? [:]) { $1 })
    }

    static func call(
        _ name: String, runtime: String, at: TimeInterval, status: Int? = 200, refusal: String? = nil,
        method: String = "GET", path: String = "/"
    ) -> AuditEvent {
        var detail = ["event": "request", "method": method, "path": "/s/\(name)\(path)"]
        if let status { detail["upstreamStatus"] = String(status) }
        if let refusal { detail["refusal"] = refusal }
        return AuditEvent(
            time: now.addingTimeInterval(-at), kind: .secretUse, decision: refusal == nil ? .allowed : .denied,
            subject: name, runtime: runtime, source: "secret-gateway", detail: detail)
    }

    static let fourKeys: [SecretDefinition] = [
        gateway("OPENAI_API_KEY", "https://api.openai.com/v1"),
        gateway("STRIPE_KEY", "https://api.stripe.com"),
        gateway("GITHUB_TOKEN", "https://api.github.com", allow: [.preset(.githubRead)]),
        gateway("ANTHROPIC_API_KEY", "https://api.anthropic.com"),
    ]

    static var fourKeysEvents: [AuditEvent] {
        var events = [
            staged("OPENAI_API_KEY", runtime: "r1", agent: "codex", at: 7_200),
            staged("STRIPE_KEY", runtime: "r2", command: "npm test", at: 4_000),
            staged("GITHUB_TOKEN", runtime: "r3", command: "gh pr create", at: 300),
            staged("ANTHROPIC_API_KEY", runtime: "r4", at: 900),
        ]
        events += (0..<41).map { call("OPENAI_API_KEY", runtime: "r1", at: 120 + Double($0) * 10) }
        events.append(call("STRIPE_KEY", runtime: "r2", at: 3_700))
        events.append(call("GITHUB_TOKEN", runtime: "r3", at: 200))
        events.append(call("GITHUB_TOKEN", runtime: "r3", at: 100, status: nil, refusal: "outsideAllowRules",
                           method: "POST", path: "/graphql"))
        events.append(call("ANTHROPIC_API_KEY", runtime: "r4", at: 800, status: 401))
        return events.sorted { $0.time < $1.time }
    }

    @Test func theGlance_matchesTheFrame() {
        let report = KeysGlance.report(Self.fourKeys, events: Self.fourKeysEvents, now: Self.now)
        #expect(KeysGlance.text(report, now: Self.now) == """
            rv keys · 4 keys kept by rv · 2 need you

                Name               Provider   Last used
              ✓ OPENAI_API_KEY     openai     codex · 2m ago · 41 calls
              ✓ STRIPE_KEY         stripe     npm test · 1h ago
              ◐ GITHUB_TOKEN       github     gh pr create needs POST /graphql
              ✕ ANTHROPIC_API_KEY  anthropic  rejected (401) · rotated?

            > Fix it: rv secrets add ANTHROPIC_API_KEY

            """)
    }

    @Test func json_hasStableFields_andNoValue() throws {
        let report = KeysGlance.report(Self.fourKeys, events: Self.fourKeysEvents, now: Self.now)
        #expect(report.needsYou == 2)
        #expect(report.next == "rv secrets add ANTHROPIC_API_KEY")
        let github = try #require(report.keys.first { $0.name == "GITHUB_TOKEN" })
        #expect(github.state == .needsRule)
        #expect(github.refused == "POST /graphql")
        #expect(github.next == "rv secrets edit GITHUB_TOKEN --allow \"POST /graphql\"")
        let openAI = try #require(report.keys.first { $0.name == "OPENAI_API_KEY" })
        #expect(openAI.callsLast7Days == 41)
        #expect(openAI.lastUsedBy == "codex")
        #expect(openAI.sendsTo == "api.openai.com")
        let json = try RobotJSON.encode(report, options: .pretty)
        #expect(json.contains("\"state\" : \"rejected\""))
        #expect(json.contains("lastUsedAt") == false)
    }

    @Test func aRuleThatNowAllowsTheCall_clearsTheNeed() {
        var keys = Self.fourKeys
        keys[2] = Self.gateway(
            "GITHUB_TOKEN", "https://api.github.com", allow: [.preset(.githubRead), GatewayAllowance("POST /graphql")!])
        let report = KeysGlance.report(keys, events: Self.fourKeysEvents, now: Self.now)
        #expect(report.keys[2].state == .working)
        #expect(report.needsYou == 1)
    }

    @Test func aLaterGoodCallClearsARejection() {
        var events = Self.fourKeysEvents
        events.append(Self.call("ANTHROPIC_API_KEY", runtime: "r4", at: 10))
        let report = KeysGlance.report([Self.fourKeys[3]], events: events, now: Self.now)
        #expect(report.keys[0].state == .working)
        // With every key working, the next step is an everyday word.
        #if os(macOS)
        #expect(report.next == "rv claude")
        #else
        #expect(report.next == "rv keys add")
        #endif
    }

    @Test func refusalsMatchTheUpstreamPath() {
        let openAI = Self.gateway("OPENAI_API_KEY", "https://api.openai.com/v1", allow: [GatewayAllowance("POST /v1/chat/**")!])
        let events = [Self.call("OPENAI_API_KEY", runtime: "r", at: 60, status: nil, refusal: "outsideAllowRules",
                                method: "POST", path: "/files")]
        let row = KeysGlance.report([openAI], events: events, now: Self.now).keys[0]
        #expect(row.refused == "POST /v1/files")
        // An old refusal no longer needs you.
        let old = [Self.call("OPENAI_API_KEY", runtime: "r", at: 2 * 86_400, status: nil, refusal: "outsideAllowRules",
                             method: "POST", path: "/files")]
        #expect(KeysGlance.report([openAI], events: old, now: Self.now).keys[0].state == .working)
    }

    /// The agent chose the refused request's method and path: a `*` in it
    /// must never become a wildcard rule on the owner's fix line.
    @Test func aWildcardInARefusedPath_isNeverOfferedAsTheFix() {
        let github = Self.fourKeys[2]
        for (method, path) in [("DELETE", "/**"), ("DELETE", "/repos/*"), ("GET", "/a*b"), ("*", "/user"), ("get", "/user")] {
            let events = [Self.call("GITHUB_TOKEN", runtime: "r", at: 60, status: nil, refusal: "outsideAllowRules",
                                    method: method, path: path)]
            let report = KeysGlance.report([github], events: events, now: Self.now)
            #expect(report.keys[0].state != .needsRule, "\(method) \(path)")
            #expect(report.next.contains("--allow") == false, "\(method) \(path)")
        }
    }

    @Test func unusedExpiredAndSoon() {
        let keys = [
            Self.gateway("A_KEY", "https://api.acme.com"),
            Self.gateway("B_KEY", "https://api.acme.com", expires: Self.now.addingTimeInterval(-60)),
            Self.gateway("C_KEY", "https://api.acme.com", expires: Self.now.addingTimeInterval(3 * 86_400)),
        ]
        let report = KeysGlance.report(keys, events: [], now: Self.now)
        #expect(report.keys.map(\.state) == [.unused, .expired, .expiresSoon])
        let text = KeysGlance.text(report, now: Self.now)
        #expect(text.contains("✓ A_KEY  acme      no calls yet"))
        #expect(text.contains("✕ B_KEY  acme      expired "))
        #expect(text.contains("◐ C_KEY  acme      no calls yet · expires "))
        #expect(text.hasSuffix("> Fix it: rv secrets add B_KEY --expires DATE\n"))
    }

    @Test func noKeys() {
        let report = KeysGlance.report([], events: [], now: Self.now)
        #expect(KeysGlance.text(report, now: Self.now) == "rv keys · no keys\n\n> No keys yet. Copy one, then: rv keys add\n")
        let colour = Palette(for: ColorCapability(colorsEnabled: true))
        #expect(KeysGlance.text(report, now: Self.now, palette: colour).hasPrefix(Ink(colour).badge + "  " + Ink(colour).name("keys")))
    }

    @Test func runLabels_neverCarryAValue() {
        #expect(SecretRunCommand.label(["npm", "test"]) == "npm test")
        #expect(SecretRunCommand.label(["/opt/homebrew/bin/gh", "pr", "create", "--fill"]) == "gh pr create")
        #expect(SecretRunCommand.label(["curl", "https://x?token=abc"]) == "curl")
        #expect(SecretRunCommand.label(["node", "sk-live-AbC123"]) == "node")
        #expect(SecretRunCommand.label(["node", "deadbeef1234"]) == "node")
        #expect(SecretRunCommand.label(["./My Tool"]) == nil)
    }
}
