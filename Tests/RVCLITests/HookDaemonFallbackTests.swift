import Foundation
import Testing
import RVDomain
import RVHooks
import RVIPC
import RVService
import RVXPC
import Synchronization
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

    @Test func whenDownParsesExactValuesAndDefaultsToAllow() {
        // Unset is the default allow (SPEC build 29: rvd down or hung runs,
        // noted). Only the exact stricter values opt in.
        #expect(HookWhenDown(environmentValue: nil) == .allow)
        #expect(HookWhenDown(environmentValue: "") == .allow)
        #expect(HookWhenDown(environmentValue: "ask") == .ask)
        #expect(HookWhenDown(environmentValue: "deny") == .deny)
        // Anything else is the default, already the loosest rendering.
        #expect(HookWhenDown(environmentValue: "allow") == .allow)
        #expect(HookWhenDown(environmentValue: "ALLOW") == .allow)
        #expect(HookWhenDown(environmentValue: "ASK") == .allow)
        #expect(HookWhenDown(environmentValue: "DENY") == .allow)
        #expect(HookWhenDown(environmentValue: "1") == .allow)
    }

    /// The default: rvd not running (unreachable, stopped) runs on the
    /// host's allow wire with the down notice; a running rvd that did not
    /// answer (timeout, connection) stops, as do input, identity and
    /// protocol failures (review of build 29: a padded command made rvd
    /// late on purpose).
    @Test(arguments: HookHost.allCases)
    func defaultAllowRunsDownClassesOnly(host: HookHost) {
        let codecAllow = productionHostCodec(host).encodeAllow()
        let runs = HookWire(
            stdout: codecAllow.stdout, exitCode: codecAllow.exitCode,
            stderr: HookDaemonFallback.downAllowMessage + "\n")
        for failure in [HookDaemonFailure.unreachable, .stopped] {
            #expect(HookDaemonFallback.wire(host: host, failure: failure, mode: .allow, owner: .unknown) == runs)
            #expect(HookDaemonFallback.notesMiss(host: host, failure: failure, mode: .allow, ownerObserves: false))
        }
        for failure in [HookDaemonFailure.timeout, .connection] {
            let message = HookDaemonFallback.message(for: failure, owner: .unknown)
            #expect(HookDaemonFallback.wire(host: host, failure: failure, mode: .allow, owner: .unknown)
                == productionHostCodec(host).encodeDeny(reason: message, rule: nil))
            #expect(HookDaemonFallback.notesMiss(host: host, failure: failure, mode: .allow, ownerObserves: false))
        }
        for failure in [HookDaemonFailure.untrusted, .protocol] {
            let message = HookDaemonFallback.message(for: failure, owner: .unknown)
            #expect(HookDaemonFallback.wire(host: host, failure: failure, mode: .allow, owner: .unknown)
                == productionHostCodec(host).encodeDeny(reason: message, rule: nil))
        }
    }

    @Test func downAllowMessageMatchesTheCClient() throws {
        let cSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/rv-c/hook_fallback.c"),
            encoding: .utf8
        )
        #expect(cSource.contains("kDownAllowMessage[] =\n    \"\(HookDaemonFallback.downAllowMessage)\";"))
        #expect(HookDaemonFallback.downAllowMessage.contains("rv doctor"))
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
        #expect(cSource.contains(#""\xE2\x9C\x95 rv stopped this \xC2\xB7 %s\nDon't retry it yet. Ask %s to run  %s.""#))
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
            #expect(message == "✕ rv stopped this · \(why)\n\(step)")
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
            ✕ rv stopped this · rv was too slow to answer, so nothing ran
            rv is restarting itself. Run the same command again in about 5 seconds. \
            If it stops again, ask your user to run  rv doctor.
            """)
        let down = HookDaemonFallback.message(for: .unreachable, owner: .unknown)
        #expect(down.hasPrefix("✕ rv stopped this · rv wasn't running, so nothing ran\n"))
        #expect(down.contains("\n\(HookDaemonFallback.retryAgain) "))
        for failure in [HookDaemonFailure.untrusted, .protocol, .connection, .stopped] {
            #expect(HookDaemonFallback.again(for: failure) == nil, "\(failure)")
            #expect(HookDaemonFallback.message(for: failure, owner: .unknown).contains("again") == false)
        }
        // A stop on every host, in every mode: a running rvd that did not
        // answer in time is never "rvd down" (review of build 29).
        for host in HookHost.allCases {
            let codecDeny = productionHostCodec(host).encodeDeny(reason: slow, rule: nil)
            for mode in [HookWhenDown.ask, .deny, .allow] {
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
        #expect(cSource.contains(#""\xE2\x9C\x95 rv stopped this \xC2\xB7 %s\n%s If it stops again, ask %s to run  %s.""#))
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

        // A slow or dropped rvd may be mid-decision: even in ask mode it
        // stops, never the requester's prompt.
        for failure in [HookDaemonFailure.timeout, .connection] {
            let stopped = HookDaemonFallback.wire(host: .claude, failure: failure, mode: .ask, owner: .unknown)
            #expect(stopped.stdout.contains(#""permissionDecision":"deny""#), "\(failure)")
        }
        // A known-stopped rvd is not running, like an absent one: ask
        // prompts (the default runs it, so ask is never looser).
        let stoppedMessage = HookDaemonFallback.message(for: .stopped, owner: .unknown)
        let stoppedClaude = HookDaemonFallback.wire(host: .claude, failure: .stopped, mode: .ask, owner: .unknown)
        #expect(stoppedClaude.exitCode == 0)
        #expect(stoppedClaude.stdout.contains(#""permissionDecision":"ask""#))
        #expect(stoppedClaude.stdout.contains(Self.inJSON(stoppedMessage)))
        let stoppedCursor = try Self.json(HookDaemonFallback.wire(host: .cursor, failure: .stopped, mode: .ask, owner: .unknown))
        #expect(stoppedCursor["permission"] as? String == "ask")
        #expect(HookDaemonFallback.wire(host: .codex, failure: .stopped, mode: .ask, owner: .unknown)
            == productionHostCodec(.codex).encodeDeny(reason: stoppedMessage, rule: nil))
    }

    @Test(arguments: HookHost.allCases)
    func everyHostRendersEachMode(host: HookHost) throws {
        for failure in HookDaemonFailure.allCases {
            let message = HookDaemonFallback.message(for: failure, owner: .unknown)
            let codecDeny = productionHostCodec(host).encodeDeny(reason: message, rule: nil)

            #expect(HookDaemonFallback.wire(host: host, failure: failure, mode: .deny, owner: .unknown) == codecDeny)
            // Unset: rvd not running runs; a slow or dropped rvd,
            // impersonation and a garbled reply still stop.
            let unset = HookDaemonFallback.wire(host: host, failure: failure, mode: .allow, owner: .unknown)
            if failure != .unreachable, failure != .stopped {
                #expect(unset == codecDeny)
            } else {
                #expect(unset.stdout == productionHostCodec(host).encodeAllow().stdout)
                #expect(unset.exitCode == productionHostCodec(host).encodeAllow().exitCode)
                #expect(unset.stderr == HookDaemonFallback.downAllowMessage + "\n")
            }

            let ask = HookDaemonFallback.wire(host: host, failure: failure, mode: .ask, owner: .unknown)
            if failure != .unreachable, failure != .stopped {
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
            for mode in [HookWhenDown.ask, .deny, .allow] {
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
            ([:], .allow),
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
        // rv doctor's proof call keeps guarding with rvd down, as under
        // `rv observe on`: it proves the hook stops.
        let proofStdin = #"{"rv_proof":"\#(String(repeating: "0", count: 64))","tool_name":"Bash"}"#
        let proof = await CLIProcess.$context.withValue(CLIProcess.Context(environment: [:])) {
            await client.hookEvaluate(host: .claude, stdin: proofStdin)
        }
        #expect(proof == HookDaemonFallback.wire(host: .claude, failure: .unreachable, mode: .deny, owner: .unknown))
        // No transport proves nothing about rvd: `.connection`, a stop
        // under the default too.
        let unset = await CLIProcess.$context.withValue(CLIProcess.Context(environment: [:])) {
            await ServiceClient(transport: nil).hookEvaluate(host: .claude, stdin: "{}")
        }
        #expect(unset == HookDaemonFallback.wire(host: .claude, failure: .connection, mode: .allow, owner: .unknown))
        #expect(unset == HookDaemonFallback.wire(host: .claude, failure: .connection, mode: .deny, owner: .unknown))
        #expect(unset.stdout.contains("\"deny\""))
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

    /// Under the default a garbled reply is not "rvd down": it still denies.
    @Test func undecodableReplyDeniesUnderTheDefaultAllow() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
            sendReply: Data("{not json".utf8)
        )
        let client = try isolatedClient(transport: transport)
        let wire = await client.hookEvaluate(host: .claude, stdin: "{}", whenDown: .allow)
        #expect(wire == HookDaemonFallback.wire(host: .claude, failure: .protocol, mode: .deny, owner: .unknown))
        #expect(wire.stdout.contains("\"deny\""))
    }

    /// Under the default an absent rvd runs the call and a slow or dropped
    /// one stops, whatever the owner's observe choice; each is noted with
    /// its own class.
    @Test func absentDaemonRunsAndSlowOneStopsUnderTheDefault() async throws {
        for (error, failure) in [(ServiceTransportError.connectFailed, HookDaemonFailure.unreachable),
                                 (.timeout, .timeout), (.interrupted, .connection)] {
            let notes = Mutex<[HookMissNote]>([])
            var client = try isolatedClient(transport: ScriptedTransport(
                ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: "1.0.0", status: .ok),
                sendError: error))
            client.missNotes = { note in notes.withLock { $0.append(note) } }
            let wire = await client.hookEvaluate(
                host: .codex, stdin: "{}", whenDown: .allow, ownerObserves: { _ in true },
                rvdStateAllowsObserve: {
                    Issue.record("marker read under the default")
                    return false
                })
            #expect(wire == HookDaemonFallback.wire(host: .codex, failure: failure, mode: .allow, owner: .unknown))
            if failure == .unreachable {
                #expect(wire.exitCode == 0 && wire.stdout.isEmpty)
            } else {
                #expect(wire.exitCode == 2, "\(failure): a running rvd that did not answer stops")
            }
            #expect(notes.withLock { $0 }.map(\.reason) == [HookDaemonFallback.rule(for: failure)])
        }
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
