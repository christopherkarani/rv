import Foundation
import RVDomain
import RVIPC
import Testing

/// rv doctor's probe marker shapes logging only, and only for its own
/// harmless command.
struct HookProbeTests {
    @Test func theTagNeedsTheMarkerAndTheProbesOwnCommand() {
        #expect(HookProbe.logTag(probe: .doctor, command: HookProbe.command) == "doctor")
        #expect(HookProbe.logTag(probe: nil, command: HookProbe.command) == nil)
        // A forged marker on any other command tags nothing.
        #expect(HookProbe.logTag(probe: .doctor, command: "rm -rf ~") == nil)
        #expect(HookProbe.logTag(probe: .doctor, command: HookProbe.command + "; rm -rf ~") == nil)
        #expect(HookProbe.logTag(probe: .doctor, command: nil) == nil)
    }

    @Test func theMarkerRoundTripsAndUnknownValuesAreIgnored() throws {
        let params = HookEvaluateParams(host: .claude, stdin: HookProbe.claudeStdin, clientSemver: "1.0.0", probe: .doctor)
        let data = try JSONEncoder().encode(params)
        #expect(try JSONDecoder().decode(HookEvaluateParams.self, from: data) == params)
        let plain = try JSONEncoder().encode(HookEvaluateParams(host: .claude, stdin: "{}"))
        #expect(String(decoding: plain, as: UTF8.self).contains("probe") == false)
        let odd = Data(#"{"host":"claude","stdin":"{}","probe":"anything"}"#.utf8)
        #expect(try JSONDecoder().decode(HookEvaluateParams.self, from: odd).probe == nil)
    }

    @Test func theProbeStdinIsAClaudePreToolUseCall() throws {
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(HookProbe.claudeStdin.utf8)) as? [String: Any])
        #expect(object["hook_event_name"] as? String == "PreToolUse")
        #expect((object["tool_input"] as? [String: Any])?["command"] as? String == HookProbe.command)
    }
}
