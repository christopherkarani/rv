import Testing
import RVDomain
@testable import RVEngine

@Suite("CommandPeel")
struct CommandPeelTests {
    @Test func peel_sudo_sharesMatchingAndExecuting() {
        let command = ShellCommand(rawValue: "sudo git reset --hard")
        guard case .complete(let matching, let executing, let layers) = CommandPeelCore.peel(command)
        else {
            Issue.record("sudo git reset must peel completely")
            return
        }
        #expect(matching == Normalize.matchingView(of: command))
        #expect(matching.rawValue == "git reset --hard")
        #expect(executing.rawValue == "git reset --hard")
        #expect(layers == [.sudo])
        #expect(
            analyzeGit(executing) == analyzeGit(ExecutingCommand(rawValue: "git reset --hard"))
        )
    }
}
