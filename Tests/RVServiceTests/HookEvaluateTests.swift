import Foundation
import Synchronization
import Testing
import RVDomain
import RVEngine
import RVHooks
import RVPolicy
import RVIPC
#if canImport(XPC)
import RVXPC
@preconcurrency import XPC
#endif
@testable import RVService

private let canonicalResetHardDeny =
    "RV · Blocked. Destroys uncommitted changes. Use 'git stash' first."

struct HookEvaluateTests {
    @Test func implicitHello_grokResetHardReturnsCanonicalDenyWire() async throws {
        let runtime = try isolatedRuntime()
        let stdin = try grokFixture("deny-git-reset-hard.json")
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .grok, stdin: stdin, clientSemver: ProtocolVersion.serviceSemver),
            handshakeOK: false,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("implicit hello hookEvaluate must dispatch")
            return
        }
        #expect(reply.via == .service)
        #expect(reply.serviceSemver == ProtocolVersion.serviceSemver)
        #expect(reply.exitCode == 0)
        let json = try grokDenyJSON(reply.stdout)
        try assertGrokMintedResetHard(json)
    }

    @Test func implicitHello_claudeResetHardReturnsAskDenyWire() async throws {
        let runtime = try isolatedRuntime()
        let stdin = try claudeFixture("deny-git-reset-hard.json")
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .claude, stdin: stdin, clientSemver: ProtocolVersion.serviceSemver),
            handshakeOK: false,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("implicit hello claude hookEvaluate must dispatch")
            return
        }
        #expect(reply.via == .service)
        #expect(reply.exitCode == 0)
        let json = try #require(
            JSONSerialization.jsonObject(with: Data(reply.stdout.utf8)) as? [String: Any]
        )
        let specific = json["hookSpecificOutput"] as? [String: Any]
        #expect(specific?["permissionDecision"] as? String == "deny")
        #expect((json["systemMessage"] as? String)?.contains("\n  You    ") == true)
        #expect((specific?["permissionDecisionReason"] as? String)?.hasPrefix("rv stopped this") == true)
        #expect(reply.stdout.contains("\"permissionDecision\":\"ask\"") == false)
        #expect(reply.stdout.contains("\"decision\":\"ask\"") == false)
        #expect(reply.stdout.contains("\"decision\":\"allow\"") == false)
        #expect(reply.stdout.contains("\"continuation\":\"hostNative\"") == false)
    }

    @Test func hookEvaluate_unauthenticatedPeerDenied() async throws {
        let runtime = try isolatedRuntime()
        let stdin = try grokFixture("deny-git-reset-hard.json")
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .grok, stdin: stdin, clientSemver: ProtocolVersion.serviceSemver),
            handshakeOK: true,
            context: .unauthenticated
        )
        let response = try IPCJSON.decode(IPCResponse.self, from: incoming.frame)
        guard case .error(.authorizationDenied) = response.result else {
            Issue.record("peerless hookEvaluate must deny, got \(response.result)")
            return
        }
        if case .hookEvaluate = response.result {
            Issue.record("denied consult must not return a wire")
        }
    }

    /// Warm-rvd hook evaluation must resolve packs through the same door as
    /// the rv-cli miss path (`EvaluationWorld.walkedPackIDs`), never a hardcoded
    /// day-one set: a config that disables `core.git` must allow here, or
    /// warm and cold rvd would decide the same command differently.
    @Test func hookEvaluate_resolvesPacksFromConfig_notDayOne() async throws {
        let home = try isolatedHomeDirectory()
        let configDir = home.appendingPathComponent(".config/rv", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try Data("[packs]\ndisabled = [\"core.git\"]\n".utf8)
            .write(to: configDir.appendingPathComponent("config.toml"))
        let runtime = try isolatedRuntime(home: HomeDirectory(validating: home.path))

        let stdin = try grokFixture("deny-git-reset-hard.json")
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .grok, stdin: stdin, clientSemver: ProtocolVersion.serviceSemver),
            handshakeOK: false,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("config-resolved hookEvaluate must dispatch")
            return
        }
        // core.git disabled by readable config => no rule matches => allow.
        // The day-one-hardcoded path would deny; this assertion fails there.
        #expect(reply.stdout.isEmpty)
        #expect(reply.exitCode == 0)
    }

    @Test func majorSemver_doesNotEvaluate() async throws {
        let runtime = try isolatedRuntime()
        let stdin = try grokFixture("deny-git-reset-hard.json")
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .grok, stdin: stdin, clientSemver: "2.0.0"),
            handshakeOK: false,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == false)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .error(.protocolSkew(let reason)) = response.result else {
            Issue.record("major semver skew must error, not evaluate")
            return
        }
        #expect(reason == .majorVersion)
        #expect(reason.rawValue == "major version")
        if case .hookEvaluate = response.result {
            Issue.record("do not evaluate hookEvaluate against a major-skewed listener")
        }
    }

    @Test func missingClientSemverAndNoHello_isHandshakeRequired() async throws {
        let runtime = try isolatedRuntime()
        let stdin = try grokFixture("deny-git-reset-hard.json")
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .grok, stdin: stdin),
            handshakeOK: false,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == false)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .error(.protocolSkew(let reason)) = response.result else {
            Issue.record("hookEvaluate without clientSemver must stay handshake required")
            return
        }
        #expect(reason == .handshakeRequired)
        #expect(reason.rawValue == "handshake required")
        if case .hookEvaluate = response.result {
            Issue.record("handshake-required must not evaluate")
        }
    }

    @Test func stdinOverlay_replacesJSONStdinOnImplicitHello() async throws {
        let runtime = try isolatedRuntime()
        let overlay = Data(try grokFixture("deny-git-reset-hard.json").utf8)
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .grok, stdin: "", clientSemver: ProtocolVersion.serviceSemver),
            handshakeOK: false,
            stdinOverlay: overlay,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("overlay hookEvaluate must dispatch")
            return
        }
        #expect(reply.exitCode == 0)
        let json = try grokDenyJSON(reply.stdout)
        try assertGrokMintedResetHard(json)
    }

    @Test func emptyStdinOverlay_overridesJSONStdin() async throws {
        let runtime = try isolatedRuntime()
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(
                host: .grok,
                stdin: try grokFixture("deny-git-reset-hard.json"),
                clientSemver: ProtocolVersion.serviceSemver
            ),
            handshakeOK: false,
            stdinOverlay: Data(),
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("empty overlay must still dispatch")
            return
        }
        let json = try grokDenyJSON(reply.stdout)
        #expect(json["decision"] as? String == "deny")
        #expect(json["reason"] as? String != canonicalResetHardDeny)
    }

    @Test func stdinOverlay_winsOverJSONAllowStdin() async throws {
        let runtime = try isolatedRuntime()
        let overlay = Data(try grokFixture("deny-git-reset-hard.json").utf8)
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(
                host: .grok,
                stdin: try grokFixture("allow-git-status.json"),
                clientSemver: ProtocolVersion.serviceSemver
            ),
            handshakeOK: false,
            stdinOverlay: overlay,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("overlay must dispatch hookEvaluate")
            return
        }
        let json = try grokDenyJSON(reply.stdout)
        #expect(json["decision"] as? String == "deny")
    }

    @Test func invalidUTF8StdinOverlay_isDecodeFailedAndDoesNotEvaluate() async throws {
        let runtime = try isolatedRuntime()
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(
                host: .grok,
                stdin: try grokFixture("deny-git-reset-hard.json"),
                clientSemver: ProtocolVersion.serviceSemver
            ),
            handshakeOK: false,
            stdinOverlay: Data([0xFF, 0xFE])
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == false)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .error(.decodeFailed) = response.result else {
            Issue.record("invalid UTF-8 overlay must be decodeFailed, not evaluate")
            return
        }
        if case .hookEvaluate = response.result {
            Issue.record("invalid overlay must not return hookEvaluate")
        }
    }

    @Test func missingStdinOverlay_keepsJSONStdin() async throws {
        let runtime = try isolatedRuntime()
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(
                host: .grok,
                stdin: try grokFixture("allow-medium-stash-drop.json"),
                clientSemver: ProtocolVersion.serviceSemver
            ),
            handshakeOK: false,
            stdinOverlay: nil,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("JSON stdin must still dispatch")
            return
        }
        #expect(reply.stdout.isEmpty)
        #expect(reply.exitCode == 0)
    }

    @Test func grokStashDrop_emptyStdout() async throws {
        let runtime = try isolatedRuntime()
        let stdin = try grokFixture("allow-medium-stash-drop.json")
        let incoming = await runtime.handleIncoming(
            try hookEvaluateBody(host: .grok, stdin: stdin, clientSemver: ProtocolVersion.serviceSemver),
            handshakeOK: false,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .hookEvaluate(let reply) = response.result else {
            Issue.record("stash drop must dispatch hookEvaluate")
            return
        }
        #expect(reply.via == .service)
        #expect(reply.stdout.isEmpty)
        #expect(reply.exitCode == 0)
    }

    @Test func unknownHost_failsDecodeAsDecodeFailedAndDoesNotEvaluate() async throws {
        let runtime = try isolatedRuntime()
        let frame = String(
            data: try IPCJSON.encode(
                IPCRequest(
                    method: .hookEvaluate(
                        HookEvaluateParams(
                            host: .grok,
                            stdin: try grokFixture("deny-git-reset-hard.json"),
                            clientSemver: ProtocolVersion.serviceSemver
                        )
                    )
                )
            ),
            encoding: .utf8
        )
        let hostile = try #require(frame.map {
            $0.replacingOccurrences(of: "\"host\":\"grok\"", with: "\"host\":\"nope\"")
        })
        let incoming = await runtime.handleIncoming(Data(hostile.utf8), handshakeOK: true, context: peerHookContext())
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .error(.decodeFailed) = response.result else {
            Issue.record("unknown host on the wire must fail decode")
            return
        }
        if case .hookEvaluate = response.result {
            Issue.record("unknown host must not return hookEvaluate")
        }
    }

    @Test func oldEvaluate_staysDeniedAfterHookEvaluate() async throws {
        let runtime = try isolatedRuntime()
        let hook = await runtime.handleIncoming(
            try hookEvaluateBody(
                host: .grok,
                stdin: try grokFixture("allow-medium-stash-drop.json"),
                clientSemver: ProtocolVersion.serviceSemver
            ),
            handshakeOK: false,
            context: peerHookContext()
        )
        #expect(hook.handshakeAccepted == true)

        // Step 8: generic `.evaluate` (grant-spending, no host envelope)
        // stays denied for all IPC callers; hooks are the one spending
        // door. Diagnostics degrade to in-process peek client-side.
        let incoming = await runtime.handleIncoming(
            try evaluateBody(command: "git reset --hard", clientSemver: ProtocolVersion.serviceSemver),
            handshakeOK: hook.handshakeAccepted,
            context: peerHookContext()
        )
        let data = incoming.frame
        let ok = incoming.handshakeAccepted
        #expect(ok == true)
        let response = try IPCJSON.decode(IPCResponse.self, from: data)
        guard case .error(.authorizationDenied) = response.result else {
            Issue.record("old evaluate must stay denied, got \(response.result)")
            return
        }
        if case .evaluate = response.result {
            Issue.record("denied evaluate must not return a result")
        }
    }

    @Test func hookEvaluate_doesNotLogCommandText() async throws {
        let log = RecordingLog()
        let runtime = try isolatedRuntime(log: log)
        _ = await runtime.handleIncoming(
            try hookEvaluateBody(
                host: .grok,
                stdin: try grokFixture("deny-git-reset-hard.json"),
                clientSemver: ProtocolVersion.serviceSemver
            ),
            handshakeOK: false,
            context: peerHookContext()
        )
        let blob = log.snapshot.map { "\($0.method)|\($0.decision ?? "")|\($0.ruleID ?? "")" }.joined()
        #expect(blob.contains("hookEvaluate"))
        #expect(blob.contains("git reset") == false)
        #expect(blob.contains("reset-hard") == false)
        #expect(blob.contains("/tmp/rv-hook-fixture") == false)
    }

    @Test func hookDoor_replyCopiesWireStderr() async throws {
        let probe = EvaluateCallProbe()
        let reply = try await HookDoor.run(
            host: .codex,
            stdin: "",
            world: hookWorld { command, cwd in
                await probe.evaluate(command, cwd: cwd)
            }
        )
        let wire = CodexHostCodec().encodeDeny(reason: malformedHookSentence(.unreadable))
        #expect(reply.stderr == wire.stderr)
        #expect(reply.stdout == wire.stdout)
        #expect(reply.exitCode == wire.exitCode)
        #expect(reply.stderr.isEmpty == false)
        #expect(probe.calls == 0)
    }

    @Test func emptyStdin_failsClosedWithDenyJSON() async throws {
        let probe = EvaluateCallProbe()
        let reply = try await HookDoor.run(
            host: .grok,
            stdin: "",
            world: hookWorld { command, cwd in
                await probe.evaluate(command, cwd: cwd)
            }
        )
        let object = try JSONSerialization.jsonObject(with: Data(reply.stdout.utf8))
        let json = try #require(object as? [String: Any])
        #expect(json["decision"] as? String == "deny")
        #expect(json["reason"] as? String == malformedHookSentence(.unreadable))
        #expect(probe.calls == 0)
        #expect(reply.exitCode == 0)
        #expect(reply.via == .service)
    }

    @Test func missingCommand_failsClosedWithDenyJSONAndDenyExitCode() async throws {
        let probe = EvaluateCallProbe()
        let reply = try await HookDoor.run(
            host: .pi,
            stdin: "{\"toolName\":\"bash\",\"input\":{}}",
            world: hookWorld { command, cwd in
                await probe.evaluate(command, cwd: cwd)
            }
        )
        let object = try JSONSerialization.jsonObject(with: Data(reply.stdout.utf8))
        let json = try #require(object as? [String: Any])
        #expect(json["decision"] as? String == "deny")
        #expect(json["reason"] as? String == malformedHookSentence(.missingCommand))
        #expect(probe.calls == 0)
        #expect(reply.exitCode == 1)
        #expect(reply.via == .service)
    }

    #if canImport(XPC)
    @Test func xpcIPCFrame_roundTripsJSONData() {
        let payload = Data("{\"decision\":\"deny\"}".utf8)
        let dictionary = xpc_dictionary_create_empty()
        XPCIPCWire.set(payload, on: dictionary)
        #expect(XPCIPCWire.key == "rv.ipc")
        #expect(XPCIPCWire.body(from: dictionary) == payload)
    }
    #endif
}

private final class EvaluateCallProbe: Sendable {
    private let box = Mutex(0)

    var calls: Int { box.withLock { $0 } }

    func evaluate(_ command: ShellCommand, cwd: WorkingDirectory?) async -> EvaluationResult {
        _ = command
        _ = cwd
        box.withLock { $0 += 1 }
        return EvaluationResult(
            outcome: .plain,
            matchingView: Normalize.matchingView(of: command)
        )
    }
}

private func grokFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("RVHooksTests/Fixtures/grok/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func claudeFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("RVHooksTests/Fixtures/claude/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func grokDenyJSON(_ stdout: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(stdout.utf8))
    return try #require(object as? [String: Any])
}

private func assertGrokMintedResetHard(_ json: [String: Any]) throws {
    #expect(json["decision"] as? String == "deny")
    let reason = try #require(json["reason"] as? String)
    let code = try #require(allowOnceUnlockCode(in: reason))
    let you = "rv unlock \(code.rawValue)  runs it once; rv keeps a copy first"
    let lines = reason.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    #expect(lines.first == "✕ Stopped · throws away changes you haven't committed")
    #expect(lines.contains("rv stopped this: it throws away changes you haven't committed."))
    // A work-losing stop: once only, never always.
    let never = "no always for this one: it loses work"
    #expect(Array(lines.suffix(2)) == ["You:     \(you)", "         \(never)"])
    #expect(json["next"] as? String == "\(you); \(never)")
    #expect(json["rule"] as? String == "core.git/reset-hard")
}

private func hookEvaluateBody(
    host: HookHost,
    stdin: String,
    clientSemver: String? = nil,
    protocolName: String = ProtocolVersion.name
) throws -> Data {
    try IPCJSON.encode(
        IPCRequest(
            protocolName: protocolName,
            method: .hookEvaluate(
                HookEvaluateParams(host: host, stdin: stdin, clientSemver: clientSemver)
            )
        )
    )
}

private func evaluateBody(
    command: String,
    clientSemver: String? = nil
) throws -> Data {
    try IPCJSON.encode(
        IPCRequest(
            method: .evaluate(
                EvaluateParams(
                    request: EvaluationRequest(
                        command: ShellCommand(rawValue: command),
                        enabledPacks: dayOnePackIDs
                    ),
                    clientSemver: clientSemver
                )
            )
        )
    )
}
