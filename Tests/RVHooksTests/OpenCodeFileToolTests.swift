import Foundation
import Testing
import RVDomain
@testable import RVHooks

/// OpenCode 2's file tools as rv's plugin sends them (`rv-guard.js.tmpl`,
/// `fileRequests`): `read` / `write` / `edit` with `args.path` (a patch is
/// one `write` or `edit` per file), `grep` / `glob` with `args.path` plus
/// `include` / `pattern`. They meet the same file door as Claude's tools.
@Suite("OpenCode file tools")
struct OpenCodeFileToolTests {
    private let codec = OpenCodeHostCodec()

    @Test(arguments: [
        (#"{"tool":"read","args":{"path":"/tmp/ws/.env"}}"#, FileToolKind.read, "/tmp/ws/.env"),
        (#"{"tool":"write","args":{"path":"src/a.ts"}}"#, FileToolKind.write, "src/a.ts"),
        (#"{"tool":"edit","args":{"path":"~/.config/rv/config.json"}}"#, FileToolKind.edit, "~/.config/rv/config.json"),
        (#"{"tool":"read","args":{"filePath":"/tmp/a.md"}}"#, FileToolKind.read, "/tmp/a.md"),
        (#"{"tool":"glob","args":{"path":"/tmp/ws","pattern":"*.swift"}}"#, FileToolKind.read, "/tmp/ws"),
    ])
    func decodesFileTool(_ stdin: String, kind: FileToolKind, path: String) {
        guard case .request(let request) = codec.decode(stdin),
              case .file(let host, let file, _, _) = request
        else {
            Issue.record("expected a file request for \(stdin)")
            return
        }
        #expect(host == .opencode)
        #expect(file.kind == kind)
        #expect(file.path.rawValue == path)
    }

    /// A search whose filter can select a secret is a read of that secret,
    /// as `ClaudeSearchTarget` reads Claude's Grep / Glob.
    @Test(arguments: [
        #"{"tool":"grep","args":{"path":"/tmp/ws","include":"*.env"}}"#,
        #"{"tool":"glob","args":{"path":"/tmp/ws","pattern":"**/.env*"}}"#,
    ])
    func secretSearchIsSecretRead(_ stdin: String) {
        guard case .request(let request) = codec.decode(stdin),
              case .file(_, let file, _, _) = request
        else {
            Issue.record("expected a file request for \(stdin)")
            return
        }
        #expect(file.kind == .read)
        #expect(file.path.rawValue.hasPrefix("/tmp/ws/"))
        #expect(SecretPathCatalog.dayOne.firstMatch(of: file.path.rawValue) != nil)
    }

    @Test func carriesCwdAndSession() {
        let stdin = #"{"tool":"write","cwd":"/tmp/ws","sessionID":"ses_1","args":{"path":"a.txt"}}"#
        guard case .request(let request) = codec.decode(stdin) else {
            Issue.record("expected a request")
            return
        }
        #expect(request.cwd?.rawValue == "/tmp/ws")
        #expect(request.session == SessionID(validating: "ses_1"))
    }

    /// A file call that names no path is an empty path (the file door
    /// denies it), never a shell request and never foreign.
    @Test func missingPathIsEmptyFile() {
        for stdin in [#"{"tool":"edit","args":{"path":""}}"#, #"{"tool":"write","args":{}}"#, #"{"tool":"read"}"#] {
            guard case .request(let request) = codec.decode(stdin),
                  case .file(_, let file, _, _) = request
            else {
                Issue.record("expected an empty file request for \(stdin)")
                continue
            }
            #expect(file.path.isEmpty)
        }
    }

    @Test func pathNotAStringIsUnreadable() {
        #expect(codec.decode(#"{"tool":"write","args":{"path":["/tmp/.env"]}}"#) == .malformed(.unreadable))
    }

    /// A cwd-wide search that cannot select a secret stays foreign, as on Claude.
    @Test func benignSearchWithoutPathIsForeign() {
        #expect(codec.decode(#"{"tool":"grep","args":{"pattern":"TODO"}}"#) == .foreign)
        #expect(codec.decode(#"{"tool":"glob","args":{"pattern":"**/*.ts"}}"#) == .foreign)
    }

    @Test func secretReadDeniesThroughTheFileDoor() async {
        let stdin = #"{"tool":"read","cwd":"/tmp/ws","args":{"path":"/tmp/ws/.env"}}"#
        let wire = await hookWire(
            host: .opencode,
            stdin: stdin,
            world: hookWorld(
                evaluate: { _, _ in
                    Issue.record("a file call must not reach the shell door")
                    return EvaluationResult(outcome: .plain)
                },
                evaluateFile: { action, _ in Self.catalogDecision(action) }
            )
        )
        #expect(wire.exitCode == 1)
        #expect(wire.stdout.contains("\"decision\":\"deny\""))
        #expect(wire.stdout.contains("core.secrets"))
    }

    @Test func plainWriteAllows() async {
        let stdin = #"{"tool":"write","cwd":"/tmp/ws","args":{"path":"/tmp/ws/src/main.swift"}}"#
        let wire = await hookWire(
            host: .opencode,
            stdin: stdin,
            world: hookWorld(
                evaluate: { _, _ in EvaluationResult(outcome: .plain) },
                evaluateFile: { action, _ in Self.catalogDecision(action) }
            )
        )
        #expect(wire.exitCode == 0)
        #expect(wire.stdout.isEmpty)
    }

    @Test func emptyPathDenies() async {
        let wire = await hookWire(
            host: .opencode,
            stdin: #"{"tool":"edit","args":{"path":""}}"#,
            world: hookWorld(
                evaluate: { _, _ in EvaluationResult(outcome: .plain) },
                evaluateFile: { action, _ in Self.catalogDecision(action) }
            )
        )
        #expect(wire.exitCode == 1)
        #expect(wire.stdout.contains("\"decision\":\"deny\""))
    }

    private static func catalogDecision(_ action: FileToolAction) -> EvaluationResult {
        guard let rule = SecretPathCatalog.dayOne.firstMatch(of: action.path.rawValue) else {
            return EvaluationResult(outcome: .plain)
        }
        let ruleID = RuleID(pack: .coreSecrets, pattern: rule.pattern)
        return EvaluationResult(
            outcome: .deny(
                Deny(ruleID: ruleID, reason: rule.reason),
                matched: RuleMatch(ruleID: ruleID, severity: .high, reason: rule.reason)
            )
        )
    }
}
