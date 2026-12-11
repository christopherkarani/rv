import Testing
import RVDomain
@testable import RVHooks

/// A stop rv raises on its own names what set it off and asks for the
/// command whole, so the agent neither guesses nor routes around it.
@Suite("Stop text: cause line")
struct StopCauseTextTests {
    @Test("self-protection: cause line, and the owner runs it whole")
    func selfProtectionCause() {
        let command = ShellCommand(rawValue: "python3 - <<'PY'")
        let result = EvaluationResult(outcome: .indeterminate(.selfProtection))
            .causedBy(.content("the program python3 reads from stdin names rv"))
        let text = hostDenyText(from: result, command: command) ?? ""
        #expect(text.contains("cause   content · the program python3 reads from stdin names rv"))
        #expect(text.contains("don't split or reword it"))
        let lines = text.split(separator: "\n")
        #expect(lines.count >= 3 && lines[1].hasPrefix("cause"))
    }

    @Test("observe floor: cause line names content")
    func observeFloorCause() {
        let result = EvaluationResult(outcome: .indeterminate(.observeUnanalyzable)).causedBy(.unreadableCode)
        let text = hostDenyText(from: result, command: ShellCommand(rawValue: "x | sh")) ?? ""
        #expect(text.contains("cause   content · part of it runs code rv can't read"))
        #expect(text.contains("don't split or reword it"))
    }

    @Test("no cause, no cause line")
    func noCause() {
        let text = hostDenyText(
            from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)), command: ShellCommand(rawValue: "x")
        ) ?? ""
        #expect(text.contains("cause") == false)
    }
}
