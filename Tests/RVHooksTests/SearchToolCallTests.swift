import RVDomain
import Testing
@testable import RVHooks

/// An agent's own search tool answers with lines of files nobody named, so
/// the door gets the `rg` that prints the same.
@Suite("Search tool calls")
struct SearchToolCallTests {
    /// The search the door is asked about. Nil: none, or no file call at all.
    private static func search(_ codec: any HostCodec, _ stdin: String) -> (path: String, printed: String?)? {
        guard case .request(.file(_, let file, _, _)) = codec.decode(stdin) else { return nil }
        #expect(file.kind == .read)
        return (file.path.rawValue, file.search?.rawValue)
    }

    private static func claude(_ input: String) -> String {
        #"{"hook_event_name":"PreToolUse","tool_name":"Grep","tool_input":\#(input)}"#
    }

    @Test(arguments: [
        (#"{"pattern":"KEY","output_mode":"content"}"#, "rg -n --hidden -e KEY -- ."),
        (#"{"pattern":"it's","path":"src","output_mode":"content","-i":true,"-n":true}"#, #"rg -n --hidden -i -e 'it'\''s' -- src"#),
        (#"{"pattern":"PORT","output_mode":"content","-A":2,"-B":"1","context":3}"#, "rg -n --hidden -A 2 -B 1 -C 3 -e PORT -- ."),
        (#"{"pattern":"KEY","output_mode":"content","glob":"*.{ts,js} !*.test.ts,!.env*"}"#,
         "rg -n --hidden -g '*.{ts,js}' -g '!*.test.ts' -g '!.env*' -e KEY -- ."),
        // The owner may have allowed `.env` alone: the rest are looked at too.
        (#"{"pattern":".","output_mode":"content","glob":".env*"}"#, "rg -n --hidden -g '.env*' -e . -- ."),
        (#"{"pattern":"KEY","output_mode":"content","type":"py","path":" "}"#, "rg -n --hidden -t py -e KEY -- ."),
        // Any line may be part of what this finds.
        (#"{"pattern":"PORT[\\s\\S]*","output_mode":"content","multiline":true}"#, "rg -n --hidden -e '' -- ."),
        // What rv can't read counts as the setting that shows more.
        (#"{"pattern":"PORT","output_mode":"content","-C":{"lines":1}}"#, "rg -n --hidden -C 10000 -e PORT -- ."),
        (#"{"pattern":"KEY","output_mode":"lines"}"#, "rg -n --hidden -e KEY -- ."),
        (#"{"pattern":7,"output_mode":"content"}"#, nil),
    ] as [(String, String?)])
    func claudeGrepIsReadAsTheSearchItRuns(_ input: String, _ wanted: String?) {
        let codec = ClaudeHostCodec()
        guard let wanted else {
            #expect(codec.decode(Self.claude(input)) == .malformed(.unreadable))
            return
        }
        #expect(Self.search(codec, Self.claude(input))?.printed == wanted)
    }

    @Test func claudeAnswersWithNamesUnlessTold() {
        let codec = ClaudeHostCodec()
        for mode in ["", #","output_mode":"files_with_matches""#, #","output_mode":"count""#, #","output_mode":null"#] {
            #expect(codec.decode(Self.claude(#"{"pattern":"KEY"\#(mode)}"#)) == .foreign)
            let named = Self.search(codec, Self.claude(#"{"pattern":"KEY","path":"/p/src"\#(mode)}"#))
            #expect(named?.path == "/p/src")
            #expect(named != nil && named?.printed == nil)
        }
    }

    /// The other agents answer with lines unless told.
    @Test(arguments: [
        ("cursor", #"{"hook_event_name":"preToolUse","tool_name":"Grep","tool_input":{"pattern":"KEY"}}"#, "rg -n --hidden -e KEY -- ."),
        ("opencode", #"{"tool":"grep","args":{"pattern":"KEY","path":"src","include":"*.ts"}}"#, "rg -n --hidden -g '*.ts' -e KEY -- src"),
        ("pi", #"{"toolName":"grep","input":{"pattern":"a.b","literal":true,"ignoreCase":true,"context":1}}"#,
         "rg -n --hidden -i -F -C 1 -e a.b -- ."),
        // Hermes leaves hidden files out.
        ("hermes", #"{"toolName":"search_files","args":{"pattern":"KEY","file_glob":"*.py"}}"#, "rg -n -g '*.py' -e KEY -- ."),
    ])
    func theOthersToo(_ agent: String, _ stdin: String, _ wanted: String) throws {
        let codecs: [String: any HostCodec] = [
            "cursor": CursorHostCodec(), "opencode": OpenCodeHostCodec(), "pi": PiHostCodec(), "hermes": HermesHostCodec(),
        ]
        #expect(Self.search(try #require(codecs[agent]), stdin)?.printed == wanted)
    }

    /// The agent and the person read what would come out and how to search the
    /// rest.
    @Test func theStopSaysHowToSearchTheRest() async {
        let deny = Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "env"), reason: UnnamedSecretRead(file: ".env").reason)
        let wire = await hookWire(
            host: .pi, stdin: #"{"toolName":"grep","input":{"pattern":"KEY"}}"#,
            world: hookWorld(
                evaluate: { _, _ in EvaluationResult(outcome: .plain) },
                evaluateFile: { _, _ in EvaluationResult(outcome: .deny(deny, matched: nil)) }))
        #expect(wire.exitCode == 1)
        #expect(wire.stdout.contains("prints the secrets in .env"))
        #expect(wire.stdout.contains("rg -g '!.env*' -n --hidden -e KEY -- ."))
    }
}
