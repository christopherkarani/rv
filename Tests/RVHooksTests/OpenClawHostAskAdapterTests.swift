import Foundation
import RVDomain
import RVHooks
import Testing

private let resetHardReason =
    "RV · Blocked. Destroys uncommitted changes. Use 'git stash' first."
private let resetHardAskReason =
    "Blocked git reset --hard (core.git/reset-hard). Run it in Terminal, or rv unlock."
private let resetHardJSON =
    "{\"decision\":\"deny\",\"reason\":\"RV · Blocked. Destroys uncommitted changes. Use 'git stash' first.\",\"rule\":\"core.git/reset-hard\"}\n"
private let askResetHardJSON =
    "{\"decision\":\"ask\",\"reason\":\"Blocked git reset --hard (core.git/reset-hard). Run it in Terminal, or rv unlock.\",\"continuation\":\"hostNative\",\"rule\":\"core.git/reset-hard\",\"next\":\"Run it in Terminal, or rv unlock.\"}\n"

private func resetHardEvent() -> [String: Any] {
    [
        "toolName": "exec",
        "params": [
            "command": "git reset --hard",
            "workdir": "/tmp/ws",
        ],
        "cwd": "/tmp/ws",
        "sessionId": "sess_1",
        "toolKind": "exec",
    ]
}

@Test func openClawHostAskAdapter_sourceIsWaitThenSpendNeverRequireApproval() throws {
    let source = try adapterSource(for: .openclaw, rvPath: "/opt/rv")
    #expect(source.contains("before_tool_call"))
    #expect(source.contains("hostAsk") == false)
    #expect(source.contains("spend") == false)
    #expect(source.contains("RV_ASK_CONFIRM") == false)
    #expect(source.contains("plugin.approval.request") == false)
    #expect(source.contains("plugin.approval.waitDecision") == false)
    #expect(source.contains("rv unlock") == false)
    #expect(source.contains("timeoutMs: RV_HOOK_TIMEOUT_MS + 15_000"))
    #expect(source.contains("requireApproval") == false)
    #expect(source.contains("allow-always") == false)
    #expect(source.contains("RV_BYPASS") == false)
}

@Test func openClawHostAskAdapter_confirmYesIgnoredAskBlocks() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        confirm: "yes",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.blockReason == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.lastStdin?.contains("git reset --hard") == true)
    #expect(result.gatewayCalls.isEmpty)
}

@Test func openClawHostAskAdapter_confirmYesIgnoredSpendStubUnused() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        confirm: "yes",
        secondStub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.block == true)
    #expect(result.blockReason == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openClawHostAskAdapter_confirmYesIgnoredBlocksWithoutSecondConsult() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        confirm: "yes"
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func openClawHostAskAdapter_confirmNoDoesNotSpend() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        confirm: "no",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.blockReason == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openClawHostAskAdapter_missingConfirmWithoutGatewayDoesNotSpend() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        gatewayAvailable: false,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.gatewayCalls.isEmpty)
}

@Test func openClawHostAskAdapter_gatewayAllowOnceIgnoredAskBlocks() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        gatewayDecision: "allow-once",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.blockReason == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.gatewayCalls.isEmpty)
    #expect(result.requestedAllowAlways == false)
}

@Test func openClawHostAskAdapter_gatewayDenyDoesNotSpend() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        gatewayDecision: "deny",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.blockReason == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openClawHostAskAdapter_gatewayAllowAlwaysIsNotAPermit() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        gatewayDecision: "allow-always",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openClawHostAskAdapter_gatewayTimeoutDoesNotSpend() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        gatewayTimeout: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func openClawHostAskAdapter_gatewayThrowDoesNotSpend() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        gatewayThrow: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func openClawHostAskAdapter_noRouteDoesNotSpend() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        gatewayNoRoute: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func openClawHostAskAdapter_registersShortBudgetAndBlocks() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        confirm: "yes",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.hookTimeoutMs == 30_000)
    #expect(result.block == true)
}

@Test func openClawHostAskAdapter_abortedConfirmDoesNotSpend() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(askResetHardJSON, exit: 1),
        confirm: "yes",
        abort: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.gatewayCalls.isEmpty)
}

@Test func openClawHostAskAdapter_denyJSONDoesNotPause() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .stdout(resetHardJSON, exit: 1),
        confirm: "yes",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.blockReason == resetHardReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

/// The owner's RV_HOOK_WHEN_DOWN=deny keeps a missing rv a stop that
/// names the fix (by default the call runs, noted: SPEC build 29).
@Test func openClawAdapter_missingRvNamesPathAndSetup() async throws {
    let result = try await runOpenClawAdapter(event: resetHardEvent(), stub: .missing, whenDown: "deny")
    #expect(result.block == true)
    #expect(result.blockReason?.hasPrefix("rv is not installed at ") == true)
    #expect(result.blockReason?.contains("`rv setup`") == true)
}

@Test func openClawAdapter_timeoutNamesBudgetAndDoctor() async throws {
    let result = try await runOpenClawAdapter(
        event: resetHardEvent(),
        stub: .sleep(seconds: 1),
        timeoutMs: 50,
        whenDown: "deny"
    )
    #expect(result.block == true)
    #expect(
        result.blockReason
            == "rv did not answer within 0.05s; the daemon may be busy or stopped. Run `rv doctor`."
    )
}

/// SPEC build 29 ("rvd down or hung"): by default a missing or hung rv
/// runs the call (noted where rv's miss notes live); `ask` keeps the stop.
@Test func openClawAdapter_missingOrHungRvRunsByDefault() async throws {
    let missing = try await runOpenClawAdapter(event: resetHardEvent(), stub: .missing)
    #expect(missing.block != true)
    let hung = try await runOpenClawAdapter(event: resetHardEvent(), stub: .sleep(seconds: 1), timeoutMs: 50)
    #expect(hung.block != true)
    let asked = try await runOpenClawAdapter(event: resetHardEvent(), stub: .missing, whenDown: "ask")
    #expect(asked.block == true)
}

@Test(arguments: [("not-json", Int32(5)), ("", Int32(6))])
func openClawAdapter_unusableOutputNamesExitCode(stdout: String, exit: Int32) async throws {
    let result = try await runOpenClawAdapter(event: resetHardEvent(), stub: .stdout(stdout, exit: exit))
    #expect(result.block == true)
    #expect(
        result.blockReason == "rv exited with code \(exit) without a usable decision. Run `rv doctor`."
    )
}

private func adapterSource(for host: HookHost, rvPath: String) throws -> String {
    try HostAdapterResources.load(for: host).rendered(rvPath: rvPath).guardingTestOwner()
}

private enum StubRV {
    case missing
    case stdout(String, exit: Int32)
    case sleep(seconds: Int)
}

private struct OpenClawAdapterRun {
    var block: Bool?
    var blockReason: String?
    var spawnCount: Int
    var lastStdin: String?
    var gatewayCalls: [String]
    var requestedAllowAlways: Bool
    var hookTimeoutMs: Int?
}

private func runOpenClawAdapter(
    event: [String: Any],
    stub: StubRV,
    confirm: String? = nil,
    gatewayAvailable: Bool = true,
    gatewayDecision: String? = nil,
    gatewayTimeout: Bool = false,
    gatewayThrow: Bool = false,
    gatewayNoRoute: Bool = false,
    abort: Bool = false,
    secondStub: StubRV? = nil,
    timeoutMs: Int? = nil,
    whenDown: String? = nil
) async throws -> OpenClawAdapterRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-openclaw-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let stubDir = root.appendingPathComponent("stub", isDirectory: true)
    try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)
    try writeOpenClawSDKStub(in: root)

    let rvPath: String
    switch stub {
    case .missing:
        rvPath = root.appendingPathComponent("missing-rv").path
    case .stdout, .sleep:
        rvPath = root.appendingPathComponent("rv-stub").path
        let script = """
        #!/bin/sh
        n=0
        if [ -n "$RV_STUB_DIR" ]; then
          mkdir -p "$RV_STUB_DIR"
          if [ -f "$RV_STUB_DIR/n" ]; then
            n=$(cat "$RV_STUB_DIR/n")
          fi
          n=$((n+1))
          echo "$n" > "$RV_STUB_DIR/n"
          echo spawned > "$RV_STUB_DIR/spawned"
          cat > "$RV_STUB_DIR/stdin.$n"
          cp "$RV_STUB_DIR/stdin.$n" "$RV_STUB_DIR/stdin"
        fi
        if [ -n "$RV_STUB_SLEEP" ]; then
          sleep "$RV_STUB_SLEEP"
        fi
        if [ "$n" -ge 2 ] && [ -n "${RV_STUB_STDOUT_2+x}" ]; then
          printf '%s' "$RV_STUB_STDOUT_2"
          exit "${RV_STUB_EXIT_2:-0}"
        fi
        if [ -n "$RV_STUB_STDOUT" ]; then
          printf '%s' "$RV_STUB_STDOUT"
        fi
        exit "${RV_STUB_EXIT:-0}"
        """
        try writeExecutableStub(script, toFile: rvPath)
    }

    var source = try adapterSource(for: .openclaw, rvPath: rvPath)
    if let timeoutMs {
        source = source.replacingOccurrences(
            of: "const RV_HOOK_TIMEOUT_MS = 15000;",
            with: "const RV_HOOK_TIMEOUT_MS = \(timeoutMs);"
        )
    }
    let adapter = root.appendingPathComponent("index.js")
    try source.write(to: adapter, atomically: true, encoding: .utf8)

    let eventData = try JSONSerialization.data(withJSONObject: event)
    let eventText = try #require(String(data: eventData, encoding: .utf8))

    var environment = ProcessInfo.processInfo.environment
    environment["HOME"] = root.path
    environment["RV_STUB_DIR"] = stubDir.path
    // Pinned per test: never the RV_HOOK_WHEN_DOWN of the shell running them.
    environment["RV_HOOK_WHEN_DOWN"] = whenDown
    environment["RV_GATEWAY_AVAILABLE"] = gatewayAvailable ? "1" : "0"
    if let confirm {
        environment["RV_ASK_CONFIRM"] = confirm
    } else {
        environment.removeValue(forKey: "RV_ASK_CONFIRM")
    }
    if let gatewayDecision {
        environment["RV_GATEWAY_DECISION"] = gatewayDecision
    }
    if gatewayTimeout {
        environment["RV_GATEWAY_TIMEOUT"] = "1"
    }
    if gatewayThrow {
        environment["RV_GATEWAY_THROW"] = "1"
    }
    if gatewayNoRoute {
        environment["RV_GATEWAY_NO_ROUTE"] = "1"
    }
    if abort {
        environment["RV_ABORT"] = "1"
    }
    if let secondStub {
        switch secondStub {
        case .stdout(let stdout, let exitCode):
            environment["RV_STUB_STDOUT_2"] = stdout
            environment["RV_STUB_EXIT_2"] = String(exitCode)
        case .missing, .sleep:
            break
        }
    }
    switch stub {
    case .missing:
        break
    case .stdout(let stdout, let exitCode):
        environment["RV_STUB_STDOUT"] = stdout
        environment["RV_STUB_EXIT"] = String(exitCode)
    case .sleep(let seconds):
        environment["RV_STUB_SLEEP"] = String(seconds)
        environment["RV_STUB_EXIT"] = "0"
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["node", harnessURL().path, adapter.path, eventText]
    process.environment = environment
    process.currentDirectoryURL = root
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()

    let text = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    #expect(process.terminationStatus == 0, "node stderr: \(err) stdout: \(text)")

    let object = try harnessObject(text)
    let mapped = object["result"] as? [String: Any]
    let spawnCountText = (
        try? String(
            contentsOf: stubDir.appendingPathComponent("n"),
            encoding: .utf8
        )
    )?.trimmingCharacters(in: .whitespacesAndNewlines)
    let spawnCount = Int(spawnCountText ?? "0") ?? 0
    let lastStdin = try? String(
        contentsOf: stubDir.appendingPathComponent("stdin"),
        encoding: .utf8
    )
    let calls = object["gatewayCalls"] as? [[String: Any]] ?? []
    let methods = calls.compactMap { $0["method"] as? String }
    let requestedAllowAlways = calls.contains { call in
        let params = call["params"] as? [String: Any]
        let allowed = params?["allowedDecisions"] as? [String] ?? []
        return allowed.contains("allow-always")
    }
    let opts = object["opts"] as? [String: Any]
    return OpenClawAdapterRun(
        block: mapped?["block"] as? Bool,
        blockReason: mapped?["blockReason"] as? String,
        spawnCount: spawnCount,
        lastStdin: lastStdin,
        gatewayCalls: methods,
        requestedAllowAlways: requestedAllowAlways,
        hookTimeoutMs: opts?["timeoutMs"] as? Int
    )
}

private func writeOpenClawSDKStub(in root: URL) throws {
    let sdk = root
        .appendingPathComponent("node_modules", isDirectory: true)
        .appendingPathComponent("openclaw", isDirectory: true)
        .appendingPathComponent("plugin-sdk", isDirectory: true)
    try FileManager.default.createDirectory(at: sdk, withIntermediateDirectories: true)
    let package = """
    {"name":"openclaw","type":"module","exports":{"./plugin-sdk/plugin-entry":"./plugin-sdk/plugin-entry.js"}}
    """
    try package.write(
        to: sdk.deletingLastPathComponent().appendingPathComponent("package.json"),
        atomically: true,
        encoding: .utf8
    )
    try """
    export function definePluginEntry(definition) {
      return definition;
    }
    """.write(
        to: sdk.appendingPathComponent("plugin-entry.js"),
        atomically: true,
        encoding: .utf8
    )
}

private func harnessURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/adapters/harness-openclaw.mjs")
}

private func harnessObject(_ text: String) throws -> [String: Any] {
    let data = try #require(text.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}
