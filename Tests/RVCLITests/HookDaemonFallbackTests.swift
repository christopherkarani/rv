import Foundation
import Testing
import RVDomain
import RVHooks
import RVIPC
import RVService
import RVXPC
@testable import RVCLI

/// Swift twin of `Sources/rv-c/tests/hook_fallback_test.c`: a daemon miss
/// is classified and rendered per `RV_HOOK_WHEN_DOWN`, never one generic deny.
@Suite(.timeLimit(.minutes(5)))
struct HookDaemonFallbackTests {
    private static let unreachable = HookDaemonFallback.message(for: .unreachable, owner: .unknown)

    /// `text` as it appears inside a JSON string on the wire.
    private static func inJSON(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private static func json(_ wire: HookWire) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
    }

    @Test func whenDownParsesExactValuesAndDefaultsToStop() {
        // Unset is a stop: a down daemon never hands the call to the
        // requester's own prompt.
        #expect(HookWhenDown(environmentValue: nil) == .stop)
        #expect(HookWhenDown(environmentValue: "") == .stop)
        #expect(HookWhenDown(environmentValue: "ask") == .ask)
        #expect(HookWhenDown(environmentValue: "deny") == .deny)
        // No bypass value: "allow" can come from agent-writable host config.
        #expect(HookWhenDown(environmentValue: "allow") == .stop)
        #expect(HookWhenDown(environmentValue: "ALLOW") == .stop)
        #expect(HookWhenDown(environmentValue: "ASK") == .stop)
        #expect(HookWhenDown(environmentValue: "1") == .stop)
    }

    @Test func messagesAreDistinctActionableAndMatchTheCClient() throws {
        let messages = HookDaemonFailure.allCases.map { HookDaemonFallback.message(for: $0, owner: .unknown) }
        #expect(Set(messages).count == messages.count)
        #expect(Self.unreachable.hasSuffix("  rv doctor."))
        #expect(HookDaemonFallback.message(for: .untrusted, owner: .unknown).hasSuffix("  rv service restart."))
        let cSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/rv-c/hook_fallback.c"),
            encoding: .utf8
        )
        #expect(cSource.contains("kDoctor[] = \"\(CommandVocabulary.Command.doctor.invocation)\""))
        #expect(cSource.contains("kRestart[] = \"rv service restart\""))
        // The C client formats the same shape the Swift notice prints.
        #expect(cSource.contains(#""\xE2\x9C\x95 Stopped \xC2\xB7 %s\nDon't retry it yet. Ask %s to run  %s.""#))
        for failure in HookDaemonFailure.allCases {
            let rule = HookDaemonFallback.rule(for: failure)
            let why = HookDaemonFallback.why(for: failure)
            let fix = HookDaemonFallback.fix(for: failure) == "rv service restart" ? "kRestart" : "kDoctor"
            #expect(cSource.contains("\"\(rule)\", \"\(why)\", \(fix)}"), "C/Swift stop drift: \(rule)")
            #expect(why.split(separator: " ").count <= stopWhyWordLimit, "\(why)")
            let message = HookDaemonFallback.message(for: failure, owner: .unknown)
            let fixCommand = HookDaemonFallback.fix(for: failure)
            let step = HookDaemonFallback.again(for: failure).map {
                "\($0) If it stops again, ask your user to run  \(fixCommand)."
            } ?? "Don't retry it yet. Ask your user to run  \(fixCommand)."
            #expect(message == "✕ Stopped · \(why)\n\(step)")
            // The rule id rides in JSON only, never the text.
            #expect(message.contains(rule) == false)
            #expect(message.contains("allow-once") == false)
            #expect(message.contains("unlock") == false)
        }
        #expect(
            HookDaemonFallback.message(for: .timeout, owner: OwnerName(gecos: "Chris Karani,,,"))
                .hasSuffix(" If it stops again, ask Chris to run  rv doctor."))
    }

    /// A slow or down rvd still stops the command; only the words change,
    /// so the agent retries in a few seconds instead of giving up. The rule
    /// ids stay, and the C client prints the same sentences.
    @Test func slowOrDownStopSaysItIsTemporary() throws {
        let slow = HookDaemonFallback.message(for: .timeout, owner: .unknown)
        #expect(slow == """
            ✕ Stopped · rv was too slow to answer, so nothing ran
            rv is restarting itself. Run the same command again in about 5 seconds. \
            If it stops again, ask your user to run  rv doctor.
            """)
        let down = HookDaemonFallback.message(for: .unreachable, owner: .unknown)
        #expect(down.hasPrefix("✕ Stopped · rv wasn't running, so nothing ran\n"))
        #expect(down.contains("\n\(HookDaemonFallback.retryAgain) "))
        for failure in [HookDaemonFailure.untrusted, .protocol, .connection, .stopped] {
            #expect(HookDaemonFallback.again(for: failure) == nil, "\(failure)")
            #expect(HookDaemonFallback.message(for: failure, owner: .unknown).contains("again") == false)
        }
        // Still a stop on every host, in every mode but the unreachable ask.
        for host in HookHost.allCases {
            let codecDeny = productionHostCodec(host).encodeDeny(reason: slow, rule: nil)
            for mode in [HookWhenDown.ask, .deny, .stop] {
                #expect(HookDaemonFallback.wire(host: host, failure: .timeout, mode: mode, owner: .unknown) == codecDeny)
            }
        }
        let cSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/rv-c/hook_fallback.c"),
            encoding: .utf8
        )
        #expect(cSource.contains("kRetryAgain[] =\n    \"\(HookDaemonFallback.retryAgain)\";"))
        #expect(cSource.contains(#""\xE2\x9C\x95 Stopped \xC2\xB7 %s\n%s If it stops again, ask %s to run  %s.""#))
    }

    @Test func askModeUsesNativeAskOnClaudeAndCursor() throws {
        let claude = HookDaemonFallback.wire(host: .claude, failure: .unreachable, mode: .ask, owner: .unknown)
        #expect(claude.exitCode == 0)
        #expect(claude.stdout == "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"\(Self.inJSON(Self.unreachable))\"},\"systemMessage\":\"\(Self.inJSON(Self.unreachable))\"}\n")
        let claudeJSON = try Self.json(claude)
        let output = try #require(claudeJSON["hookSpecificOutput"] as? [String: Any])
        #expect(output["permissionDecision"] as? String == "ask")

        let cursor = HookDaemonFallback.wire(host: .cursor, failure: .unreachable, mode: .ask, owner: .unknown)
        let cursorJSON = try Self.json(cursor)
        #expect(cursor.exitCode == 0)
        #expect(cursorJSON["permission"] as? String == "ask")
        #expect(cursorJSON["agent_message"] as? String == HookDaemonFallback.message(for: .unreachable, owner: .unknown))
        #expect(cursor.stdout.contains("Wait for the human") == false)

        // rv's Pi package asks inline (or blocks with no screen); the C
        // front door renders the same bytes (hook_fallback.c render_ask).
        let pi = HookDaemonFallback.wire(host: .pi, failure: .unreachable, mode: .ask, owner: .unknown)
        #expect(pi.exitCode == 0)
        #expect(pi.stdout == "{\"decision\":\"ask\",\"reason\":\"\(Self.inJSON(Self.unreachable))\"}\n")

        // A slow, dropped or stopped rvd may be mid-decision: even in ask
        // mode it stops, never the requester's prompt.
        for failure in [HookDaemonFailure.timeout, .connection, .stopped] {
            let stopped = HookDaemonFallback.wire(host: .claude, failure: failure, mode: .ask, owner: .unknown)
            #expect(stopped.stdout.contains(#""permissionDecision":"deny""#), "\(failure)")
        }
    }

    @Test(arguments: HookHost.allCases)
    func everyHostRendersEachMode(host: HookHost) throws {
        for failure in HookDaemonFailure.allCases {
            let message = HookDaemonFallback.message(for: failure, owner: .unknown)
            let codecDeny = productionHostCodec(host).encodeDeny(reason: message, rule: nil)

            #expect(HookDaemonFallback.wire(host: host, failure: failure, mode: .deny, owner: .unknown) == codecDeny)
            // Unset: a stop on every host and class.
            #expect(HookDaemonFallback.wire(host: host, failure: failure, mode: .stop, owner: .unknown) == codecDeny)

            let ask = HookDaemonFallback.wire(host: host, failure: failure, mode: .ask, owner: .unknown)
            if failure != .unreachable {
                // Impersonation, malformed replies and a live-but-failed
                // daemon never soften.
                #expect(ask == codecDeny)
            } else if host == .claude || host == .cursor || host == .pi || host == .opencode {
                #expect(ask.stdout.contains("\"ask\""))
                #expect(ask.stdout.contains(Self.inJSON(message)))
                #expect(ask.exitCode == 0)
            } else {
                // No ask primitive: the host's own deny wire, exit code included.
                #expect(ask == codecDeny)
            }
        }
    }

    @Test(arguments: HookHost.allCases)
    func ownerObserveStepsAsideOnlyForAnAbsentDaemon(host: HookHost) {
        let allow = productionHostCodec(host).encodeAllow()
        let stepAside = HookWire(
            stdout: allow.stdout, exitCode: allow.exitCode, stderr: HookObserveFallback.message + "\n")
        for failure in HookDaemonFailure.allCases {
            for mode in [HookWhenDown.ask, .deny, .stop] {
                let wire = HookDaemonFallback.wire(host: host, failure: failure, mode: mode, ownerObserves: true, owner: .unknown)
                if failure == .unreachable {
                    #expect(wire == stepAside)
                } else {
                    // A slow daemon (which an agent can cause) keeps the mode's
                    // render; impersonation and malformed replies still deny.
                    #expect(wire == HookDaemonFallback.wire(host: host, failure: failure, mode: mode, owner: .unknown))
                }
            }
        }
    }

    @Test func observeMessageMatchesTheCClient() throws {
        let cSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/rv-c/hook_fallback.c"),
            encoding: .utf8
        )
        #expect(cSource.contains("\"\(HookObserveFallback.message)\""), "C/Swift observe message drift")
        #expect(HookObserveFallback.message.contains("rv doctor"))
    }

    @Test func clientStepsAsideOnAMissWhenTheOwnerObserves() async throws {
        let observes: @Sendable (HookHost) -> Bool = { _ in true }
        // `.connectFailed` is the transports' positive-absence signal: connect
        // failed before any request byte was sent.
        let absent = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendError: .connectFailed
        )
        let missing = try isolatedClient(transport: absent)
        let unreachable = await missing.hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .ask, ownerObserves: observes)
        #expect(unreachable == HookDaemonFallback.wire(
            host: .claude, failure: .unreachable, mode: .ask, ownerObserves: true, owner: .unknown))
        #expect(unreachable.stdout.isEmpty && unreachable.exitCode == 0)

        // An explicit RV_HOOK_WHEN_DOWN=deny is the stricter choice and wins.
        let explicitDeny = await missing.hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .deny, ownerObserves: observes)
        #expect(explicitDeny == HookDaemonFallback.wire(host: .claude, failure: .unreachable, mode: .deny, owner: .unknown))

        // No transport resolved (Linux: XDG_RUNTIME_DIR empty or over-long) and
        // a dropped connection prove nothing about rvd: they keep asking.
        let unresolved = try await isolatedClient(transport: nil).hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .ask, ownerObserves: observes)
        #expect(unresolved == HookDaemonFallback.wire(host: .claude, failure: .connection, mode: .ask, owner: .unknown))
        let dropped = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendError: .interrupted
        )
        let drop = try await isolatedClient(transport: dropped).hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .ask, ownerObserves: observes)
        #expect(drop == HookDaemonFallback.wire(host: .claude, failure: .connection, mode: .ask, owner: .unknown),
                "a dropped connection still asks under observe")

        let slow = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendError: .timeout
        )
        let timeout = try await isolatedClient(transport: slow).hookEvaluate(
            host: .cursor, stdin: "{}", whenDown: .ask, ownerObserves: observes)
        #expect(timeout == HookDaemonFallback.wire(host: .cursor, failure: .timeout, mode: .ask, owner: .unknown),
                "a slow daemon still asks under observe")

        let skewed = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            responseResult: .error(.protocolSkew(.protocolSkew))
        )
        let protocolMiss = try await isolatedClient(transport: skewed).hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .ask, ownerObserves: observes)
        #expect(protocolMiss == HookDaemonFallback.wire(host: .claude, failure: .protocol, mode: .deny, owner: .unknown))
    }

    /// Twin of the rvd state marker cases in rv-c/tests/run.sh: under owner
    /// observe mode a miss steps aside only when the marker allows it;
    /// otherwise it renders `.stopped` through the normal ask/deny fallback.
    @Test func clientFailsClosedWhenTheMarkerSaysRvdWasStopped() async throws {
        let observes: @Sendable (HookHost) -> Bool = { _ in true }
        let absent = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendError: .connectFailed
        )
        let client = try isolatedClient(transport: absent)
        for host in [HookHost.claude, .cursor, .codex, .opencode] {
            let stopped = await client.hookEvaluate(
                host: host, stdin: "{}", whenDown: .ask, ownerObserves: observes,
                rvdStateAllowsObserve: { false })
            #expect(stopped == HookDaemonFallback.wire(host: host, failure: .stopped, mode: .ask, owner: .unknown))
            #expect(stopped.stdout.contains(Self.inJSON(HookDaemonFallback.message(for: .stopped, owner: .unknown))))
            #expect(stopped.stderr.contains("allowed without being checked") == false)

            let restarting = await client.hookEvaluate(
                host: host, stdin: "{}", whenDown: .ask, ownerObserves: observes,
                rvdStateAllowsObserve: { true })
            #expect(restarting == HookDaemonFallback.wire(
                host: host, failure: .unreachable, mode: .ask, ownerObserves: true, owner: .unknown))
        }
        // An explicit deny still wins, and outside observe mode the marker is
        // never consulted: the unreachable message stays.
        let denied = await client.hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .deny, ownerObserves: observes,
            rvdStateAllowsObserve: { false })
        #expect(denied == HookDaemonFallback.wire(host: .claude, failure: .unreachable, mode: .deny, owner: .unknown))
        let enforce = await client.hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .ask, ownerObserves: { _ in false },
            rvdStateAllowsObserve: {
                Issue.record("marker read outside observe mode")
                return false
            })
        #expect(enforce == HookDaemonFallback.wire(host: .claude, failure: .unreachable, mode: .ask, owner: .unknown))
        #expect(HookDaemonFallback.message(for: .stopped, owner: .unknown).contains("rv service restart"))
    }

    /// `.unreachable` is the only class observe mode allows on, so it is
    /// reserved for a connect that failed before anything was sent. Every
    /// other failure, including errors this classifier does not recognize,
    /// keeps ask/deny (`.connection` / `.timeout`) or always denies.
    @Test func classifiesTransportErrors() {
        #expect(HookDaemonFallback.classify(ServiceTransportError.timeout) == .timeout)
        #expect(HookDaemonFallback.classify(ServiceTransportError.connectFailed) == .unreachable)
        #expect(HookDaemonFallback.classify(ServiceTransportError.interrupted) == .connection)
        #expect(HookDaemonFallback.classify(ServiceTransportError.decodeFailed) == .protocol)
        #expect(HookDaemonFallback.classify(ServiceTransportError.unexpected) == .protocol)
        #expect(HookDaemonFallback.classify(
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad reply"))) == .protocol)
        // Unrecognized errors used to read as an absent daemon, which observe
        // mode now turns into an allow; they must not.
        #expect(HookDaemonFallback.classify(CocoaError(.coderReadCorrupt)) == .connection)
        #expect(HookDaemonFallback.classify(CancellationError()) == .connection)
#if canImport(XPC)
        #expect(HookDaemonFallback.classify(XPCEvaluateClientError.authenticationFailed) == .untrusted)
        #expect(HookDaemonFallback.classify(XPCEvaluateClientError.connectFailed) == .unreachable)
        #expect(HookDaemonFallback.classify(XPCEvaluateClientError.connectionLost) == .connection)
        #expect(HookDaemonFallback.classify(XPCEvaluateClientError.malformedReply) == .protocol)
        #expect(HookDaemonFallback.classify(XPCEvaluateClientError.cancelled) == .connection)
#endif
#if os(Linux)
        typealias Failure = UnixServiceConnection.TransportFailure
        #expect(HookDaemonFallback.classify(Failure.untrustedDaemon) == .untrusted)
        #expect(HookDaemonFallback.classify(Failure.frameTooLarge) == .protocol)
        #expect(HookDaemonFallback.classify(Failure.io(EAGAIN)) == .timeout)
        #expect(HookDaemonFallback.classify(Failure.io(EWOULDBLOCK)) == .timeout)
        #expect(HookDaemonFallback.classify(Failure.io(ECONNRESET)) == .connection)
        #expect(HookDaemonFallback.classify(Failure.io(EPIPE)) == .connection)
        #expect(HookDaemonFallback.classify(Failure.connect(EAGAIN)) == .timeout)
        #expect(HookDaemonFallback.classify(Failure.connect(ETIMEDOUT)) == .timeout)
        // A raw connect miss is not proof: only the transport, which knows the
        // socket is the uid-derived one, turns it into `.connectFailed`.
        #expect(HookDaemonFallback.classify(Failure.connect(ENOENT)) == .connection)
        #expect(HookDaemonFallback.classify(Failure.connect(ECONNREFUSED)) == .connection)
        #expect(HookDaemonFallback.classify(Failure.connect(EACCES)) == .connection)
        #expect(HookDaemonFallback.classify(Failure.noSocketPath) == .connection)
#endif
    }

#if os(Linux)
    /// Mirrors run.sh's XDG cases for the C hook: a connect miss steps aside
    /// only on the uid-derived socket, never under an agent-chosen
    /// XDG_RUNTIME_DIR.
    @Test func linuxConnectMissIsAbsentOnlyOnTheOwnerRuntimeSocket() async throws {
        let missing = "/tmp/rv-miss-\(UUID().uuidString.prefix(8))/rv/evaluate.sock"
        for (ownerRuntime, want) in [(true, HookDaemonFailure.unreachable), (false, .connection)] {
            let transport = UnixSocketServiceTransport(socketPath: missing, ownerRuntimeSocket: ownerRuntime)
            do {
                _ = try await transport.sendHookConsult(Data("{}".utf8), timeoutMs: 100)
                Issue.record("connect to a missing socket succeeded")
            } catch {
                #expect(HookDaemonFallback.classify(error) == want, "ownerRuntime=\(ownerRuntime): \(error)")
            }
        }
    }
#endif

    @Test func missingTransportIsAConnectionFailureAndFollowsMode() async throws {
        let client = try isolatedClient(transport: nil)
        let connection = HookDaemonFallback.message(for: .connection, owner: .unknown)
        let ask = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .ask)
        #expect(ask == HookDaemonFallback.wire(host: .claude, failure: .connection, mode: .ask, owner: .unknown))
        let deny = await client.hookEvaluate(host: .codex, stdin: "{}", whenDown: .deny)
        #expect(deny.exitCode == 2)
        #expect(deny.stderr.contains(connection))
        let grok = await client.hookEvaluate(host: .grok, stdin: "{}", whenDown: .ask)
        #expect(grok == HookDaemonFallback.wire(host: .grok, failure: .connection, mode: .deny, owner: .unknown),
                "hosts without an ask primitive deny")
    }

    /// An absent daemon is the one failure whose answer depends on the mode.
    /// This door reads the real owner's config, so it needs an owner who does
    /// not observe.
    @Test(.enabled(
        if: HookObserveFallback.live(host: .claude) == false && HookObserveAll.live() == false,
        "this machine's owner runs rv in observe mode"))
    func defaultModeComesFromTheProcessEnvironment() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendError: .connectFailed
        )
        let client = try isolatedClient(transport: transport)
        let cases: [([String: String], HookWhenDown)] = [
            ([:], .stop),
            ([HookWhenDown.environmentKey: "deny"], .deny),
            ([HookWhenDown.environmentKey: "ask"], .ask),
        ]
        for (environment, mode) in cases {
            let wire = await CLIProcess.$context.withValue(CLIProcess.Context(environment: environment)) {
                await client.hookEvaluate(host: .claude, stdin: "{}")
            }
            #expect(
                wire == HookDaemonFallback.wire(host: .claude, failure: .unreachable, mode: mode, owner: .unknown),
                "\(environment)")
            #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == (mode == .ask), "\(environment)")
        }
    }

    @Test func transportTimeoutIsClassifiedAndUsesTheHookBudget() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendError: .timeout
        )
        let client = try isolatedClient(transport: transport)
        let wire = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .ask)
        #expect(wire == HookDaemonFallback.wire(host: .claude, failure: .timeout, mode: .ask, owner: .unknown))
        #expect(transport.lastSendTimeoutMs == ServiceClient.hookEvaluateTimeoutMs)
        #expect(transport.sendCount == 1, "a hook request is never resent")
    }

    @Test func serviceErrorReplyIsProtocol() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            responseResult: .error(.protocolSkew(.protocolSkew))
        )
        let client = try isolatedClient(transport: transport)
        let wire = await client.hookEvaluate(host: .cursor, stdin: "{}", whenDown: .ask)
        #expect(wire == HookDaemonFallback.wire(host: .cursor, failure: .protocol, mode: .deny, owner: .unknown),
                "a protocol failure denies even in ask mode")
        #expect(wire.stdout.contains("\"deny\""))
        #expect(transport.invalidationCount == 1)
    }

    /// A reply that does not decode is no trustworthy verdict: deny (never a
    /// native ask) and drop the connection, like every other protocol failure.
    @Test func undecodableReplyDeniesUnderWhenDownAskAndInvalidates() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendReply: Data("{not json".utf8)
        )
        let client = try isolatedClient(transport: transport)
        let wire = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .ask)
        #expect(wire == HookDaemonFallback.wire(host: .claude, failure: .protocol, mode: .ask, owner: .unknown))
        #expect(wire.stdout.contains("\"deny\""))
        #expect(transport.invalidationCount == 1)
    }

    @Test func emptyReplyDeniesUnderWhenDownAsk() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok)
        )
        let client = try isolatedClient(transport: transport)
        let wire = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .ask)
        #expect(wire == HookDaemonFallback.wire(host: .claude, failure: .protocol, mode: .ask, owner: .unknown))
        #expect(wire.stdout.contains("\"deny\""))
    }

    /// Observe mode steps aside only on a positively absent daemon; a daemon
    /// that answered with garbage is present, so the hook still denies.
    @Test func undecodableReplyDeniesEvenWhenTheOwnerObserves() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendReply: Data("{not json".utf8)
        )
        let client = try isolatedClient(transport: transport)
        let wire = await client.hookEvaluate(
            host: .claude, stdin: "{}", whenDown: .ask, ownerObserves: { _ in true })
        #expect(wire == HookDaemonFallback.wire(host: .claude, failure: .protocol, mode: .ask, owner: .unknown))
        #expect(wire.stdout.contains("\"deny\""))
        #expect(transport.invalidationCount == 1)
    }
}
