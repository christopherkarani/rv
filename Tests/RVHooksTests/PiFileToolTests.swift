import Testing
import RVDomain
import RVEngine
@testable import RVHooks

/// Pi's file tools (`read`, `write`, `edit`, `grep`, `find`, `ls`) decode
/// into the same file-tool requests rv judges for Claude and Antigravity,
/// and the real catalog gate stops rv's config dir and known secrets.
private let codec = PiHostCodec()

private func piCall(_ tool: String, _ input: String, extra: String = "") -> String {
    #"{"toolName":"\#(tool)","cwd":"/tmp/ws","input":\#(input)\#(extra)}"#
}

private func decodedFile(_ stdin: String) -> FileToolAction? {
    guard case .request(let request) = codec.decode(stdin),
          case .file(let host, let action, _, _) = request,
          host == .pi
    else { return nil }
    return action
}

@Test(arguments: [
    ("read", #"{"path":"/tmp/ws/README.md"}"#, FileToolKind.read, "/tmp/ws/README.md"),
    ("write", #"{"path":"/Users/me/.config/rv/policy.toml"}"#, FileToolKind.write, "/Users/me/.config/rv/policy.toml"),
    ("edit", #"{"path":"/tmp/ws/src/a.ts"}"#, FileToolKind.edit, "/tmp/ws/src/a.ts"),
    ("grep", #"{"path":"/Users/me/.ssh/id_rsa"}"#, FileToolKind.read, "/Users/me/.ssh/id_rsa"),
    ("grep", #"{"path":"/p","glob":".env*"}"#, FileToolKind.read, "/p/.env"),
    ("find", #"{"pattern":"**/id_rsa","path":"/h"}"#, FileToolKind.read, "/h/**/id_rsa"),
    ("find", #"{"pattern":"**/.env*"}"#, FileToolKind.read, ".env"),
    ("ls", #"{"path":"/Users/me/.aws"}"#, FileToolKind.read, "/Users/me/.aws"),
])
func piFileTools_decodeToFileAction(tool: String, input: String, kind: FileToolKind, path: String) {
    let action = decodedFile(piCall(tool, input))
    #expect(action?.kind == kind, "\(tool)")
    #expect(action?.path.rawValue == path, "\(tool)")
}

@Test(arguments: ["read", "write", "edit"])
func piFileTools_missingPathIsEmptyPath(tool: String) {
    // An empty path denies (malformed), never foreign.
    #expect(decodedFile(piCall(tool, "{}"))?.path.isEmpty == true)
    #expect(decodedFile(piCall(tool, #"{"path":"  "}"#))?.path.isEmpty == true)
}

@Test func piSearchTools_cwdWideBenignSearchIsForeign() {
    // Same residual as Claude's Grep / Glob: nothing to gate.
    #expect(codec.decode(piCall("grep", #"{"glob":"*.ts"}"#)) == .foreign)
    #expect(codec.decode(piCall("find", #"{"pattern":"src/**/*.ts"}"#)) == .foreign)
    #expect(codec.decode(piCall("ls", "{}")) == .foreign)
}

@Test(arguments: ["todo", "subagent", "mcp__docs__search", "Bash_output"])
func piUnrelatedToolsStayForeign(tool: String) {
    #expect(codec.decode(piCall(tool, #"{"path":"/p/.env"}"#)) == .foreign)
}

@Test func piFileTools_nearVariantSpellingsAreGuarded() {
    #expect(decodedFile(piCall("Read", #"{"path":"/p/.env"}"#))?.kind == .read)
    #expect(decodedFile(piCall("WRITE", #"{"path":"/p/x"}"#))?.kind == .write)
}

@Test func piFileTools_nonStringPathIsUnreadable() {
    #expect(codec.decode(piCall("write", #"{"path":42}"#)) == .malformed(.unreadable))
}

@Test func piToolName_strictAndLooseTables() {
    #expect(PiToolName(wireValue: "bash").strictMatch == .shell)
    #expect(PiToolName(wireValue: "read").strictMatch == .file(.read))
    #expect(PiToolName(wireValue: "write").strictMatch == .file(.write))
    #expect(PiToolName(wireValue: "edit").strictMatch == .file(.edit))
    for name in ["grep", "find", "ls"] {
        #expect(PiToolName(wireValue: name).strictMatch == .file(.read), "\(name)")
    }
    for name in ["read", "write", "edit", "grep", "find", "ls"] {
        // The session-store scan extracts shell commands only.
        #expect(PiToolName(wireValue: name).looseMatch == .foreign, "\(name)")
        #expect(PiToolName(wireValue: name).wireValue == name)
    }
    #expect(PiToolName(wireValue: "bash").looseMatch == .shell)
}

// MARK: - prompt: no host gets a native ask

/// rv's Pi package may still send `prompt: "ui"`, but the free product
/// never asks: every spelling decodes to no prompt (way back, or stop).
@Test func piPrompt_isAlwaysNone() throws {
    let withUI = piCall("bash", #"{"command":"git branch -D old"}"#, extra: #","prompt":"ui""#)
    guard case .request(let asked) = codec.decode(withUI) else {
        Issue.record("expected request")
        return
    }
    #expect(asked.prompt == AgentPrompt.none)

    guard case .request(let quiet) = codec.decode(piCall("bash", #"{"command":"git branch -D old"}"#)) else {
        Issue.record("expected request")
        return
    }
    #expect(quiet.prompt == AgentPrompt.none)

    // Any other spelling is no screen: rv's no-prompt path (way back or stop).
    guard case .request(let other) = codec.decode(
        piCall("bash", #"{"command":"git status"}"#, extra: #","prompt":"yes""#))
    else {
        Issue.record("expected request")
        return
    }
    #expect(other.prompt == AgentPrompt.none)
    #expect(AgentPrompt.of(host: .pi, permissionMode: AgentPrompt.piPromptUI) == AgentPrompt.none)
}

@Test func piEncodeNativeAsk_isDecisionAskExitZero() {
    let wire = codec.encodeNativeAsk(reason: "rv: deletes branch \"old\"")
    #expect(wire?.exitCode == 0)
    #expect(wire?.stdout == "{\"decision\":\"ask\",\"reason\":\"rv: deletes branch \\\"old\\\"\"}\n")
}

// MARK: - end to end through the real catalog gate

private func gateWire(_ stdin: String) async -> HookWire {
    await hookWire(
        host: .pi,
        stdin: stdin,
        world: hookWorld(
            evaluate: { _, _ in EvaluationResult(outcome: .plain) },
            evaluateFile: { action, _ in evaluateFileTool(action) }
        )
    )
}

@Test func piWriteToRvConfigDir_isDeniedByRealGate() async {
    let wire = await gateWire(piCall("write", #"{"path":"/Users/me/.config/rv/policy.toml"}"#))
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
    #expect(wire.stdout.contains("core.secrets"))
    #expect(wire.exitCode == 1)
}

@Test func piReadOfKnownSecret_isDeniedByRealGate() async {
    for stdin in [
        piCall("read", #"{"path":"/Users/me/.ssh/id_ed25519"}"#),
        piCall("read", #"{"path":"/tmp/ws/.env"}"#),
        piCall("grep", #"{"path":"/tmp/ws","glob":".env*"}"#),
        piCall("find", #"{"pattern":"**/id_rsa","path":"/Users/me"}"#),
    ] {
        let wire = await gateWire(stdin)
        #expect(wire.stdout.contains("\"decision\":\"deny\""), "\(stdin)")
    }
}

@Test func piProjectFile_isAllowedByRealGate() async {
    for stdin in [
        piCall("read", #"{"path":"/tmp/ws/src/main.ts"}"#),
        piCall("edit", #"{"path":"/tmp/ws/src/main.ts"}"#),
        piCall("write", #"{"path":"/tmp/ws/notes.md"}"#),
        piCall("ls", #"{"path":"/tmp/ws/src"}"#),
    ] {
        let wire = await gateWire(stdin)
        #expect(wire.stdout.isEmpty, "\(stdin)")
        #expect(wire.exitCode == 0, "\(stdin)")
    }
}

@Test func piMissingPath_isDeniedByRealGate() async {
    let wire = await gateWire(piCall("write", "{}"))
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
}
