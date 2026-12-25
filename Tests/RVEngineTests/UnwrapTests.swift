import Testing
import RVDomain
@testable import RVEngine

@Suite("Unwrap")
struct UnwrapTests {
    @Test func bashDashC_extractsInnerCommand() {
        let outcome = unwrapCommand(ShellCommand(rawValue: "bash -c 'git reset --hard'"))
        guard case .complete(let unwrapped) = outcome else {
            Issue.record("expected complete unwrap")
            return
        }
        #expect(unwrapped.command.rawValue == "git reset --hard")
        #expect(unwrapped.layers == [.bash])
    }

    @Test func envChdir_updatesWorkingDirectory() {
        let cwd = WorkingDirectory(validating: "/repo")
        let outcome = unwrapCommand(
            ShellCommand(rawValue: "env -C /tmp rm file"),
            workingDirectory: cwd
        )
        guard case .complete(let unwrapped) = outcome else {
            Issue.record("expected complete unwrap")
            return
        }
        #expect(unwrapped.command.rawValue == "rm file")
        #expect(unwrapped.layers == [.env])
        #expect(unwrapped.workingDirectory?.rawValue == "/tmp")
    }

    @Test func commandWrapper_peelsToInner() {
        let outcome = unwrapCommand(ShellCommand(rawValue: "command git reset --hard"))
        guard case .complete(let unwrapped) = outcome else {
            Issue.record("expected complete unwrap")
            return
        }
        #expect(unwrapped.command.rawValue == "git reset --hard")
        #expect(unwrapped.layers == [.command])
    }

    @Test func sizeLimit_isLimitedNotComplete() {
        let payload = String(repeating: "x", count: 200)
        let outcome = unwrapCommand(
            ShellCommand(rawValue: "bash -c '\(payload)'"),
            maxBytes: 50
        )
        guard case .limited = outcome else {
            Issue.record("expected limited, got \(outcome)")
            return
        }
    }

    @Test func capturedPythonAssignment_isNotWrapper() {
        let outcome = unwrapCommand(ShellCommand(rawValue: #"python3 -c "x = 1""#))
        guard case .complete(let unwrapped) = outcome else {
            Issue.record("expected complete, got \(outcome)")
            return
        }
        #expect(unwrapped.layers.isEmpty)
        #expect(unwrapped.command.rawValue == #"python3 -c "x = 1""#)
    }

    @Test func unquotedBashDashC_isLimited() {
        let outcome = unwrapCommand(ShellCommand(rawValue: "bash -c git reset --hard"))
        guard case .limited(let layers) = outcome else {
            Issue.record("unquoted -c must be limited, got \(outcome)")
            return
        }
        #expect(layers == [.bash])
    }

    @Test func pythonPrintOsSystem_extractsShell() {
        let outcome = unwrapCommand(
            ShellCommand(rawValue: #"python -c "print(os.system('git reset --hard'))""#)
        )
        guard case .complete(let unwrapped) = outcome else {
            Issue.record("print(os.system) must extract or limit, got \(outcome)")
            return
        }
        #expect(unwrapped.command.rawValue == "git reset --hard")
        #expect(unwrapped.layers == [.python])
    }
}
