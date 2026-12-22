import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVCLI

@Suite struct ShellWordTests {
    @Test func safePathsStayByteIdentical() {
        #expect(ShellWord.quote("/Users/me/.local/bin/rv") == "/Users/me/.local/bin/rv")
    }

    @Test func spacesAndQuotesAreSingleQuoted() {
        #expect(ShellWord.quote("/Users/a b/rv") == "'/Users/a b/rv'")
        #expect(ShellWord.quote("/Users/o'n/rv") == #"'/Users/o'\''n/rv'"#)
    }

    @Test func leadingWordRoundTripsQuote() throws {
        for value in ["/plain/rv", "/Users/a b/rv", "/Users/o'n/x y", "/a$b/`c`"] {
            let parsed = try #require(ShellWord.leadingWord(Substring(ShellWord.quote(value) + " tail")))
            #expect(parsed.word == value)
            #expect(parsed.rest == " tail")
        }
        #expect(ShellWord.leadingWord("'unterminated") == nil)
    }
}

@Suite struct HookCommandQuotingTests {
    private let rv = "/Users/a b/.local/bin/rv"
    private let interpreter = "/Users/a b/py/bin/python3"
    private let adapter = "/Users/a b/.claude/hooks/rv-guard.py"

    @Test func claudeCommandQuotesEveryPathAndParsesBack() {
        let command = SettingsMergePolicy.hookCommand(rvPath: rv, interpreter: interpreter, adapterPath: adapter)
        #expect(command
            == "RV_BINARY='/Users/a b/.local/bin/rv' \(adapterLauncher)'/Users/a b/py/bin/python3' -I -S '/Users/a b/.claude/hooks/rv-guard.py'")
        #expect(ClaudeSettingsMerge.bakedRvPath(in: command) == rv)
        #expect(SettingsMergePolicy.adapterPath(in: command) == adapter)
        #expect(SettingsMergePolicy.bakedInterpreter(in: command) == interpreter)
    }

    @Test func claudeAsksRvFirstQuotesEveryPathAndParsesBack() {
        let command = ClaudeSettingsMerge.hookCommand(rvPath: rv, interpreter: interpreter, adapterPath: adapter)
        #expect(command == claudeHookCommandText(
            rv: "'\(rv)'", interpreter: "'\(interpreter)'", adapter: "'\(adapter)'"))
        #expect(ClaudeSettingsMerge.bakedRvPath(in: command) == rv)
        #expect(SettingsMergePolicy.adapterPath(in: command) == adapter)
        #expect(SettingsMergePolicy.bakedInterpreter(in: command) == interpreter)
        #expect(SettingsMergePolicy.matchesCurrentHook(claudeHook(command), descriptor: ClaudeSettingsMerge.mergeDescriptor))
    }

    /// `env` would read such a path as an assignment and never start rv.
    @Test func claudeKeepsThePlainCommandForAnRvPathWithAnEqualsSign() {
        let command = ClaudeSettingsMerge.hookCommand(rvPath: "/a=b/rv", interpreter: interpreter, adapterPath: adapter)
        #expect(command.contains("--adapter") == false)
        #expect(SettingsMergePolicy.matchesCurrentHook(claudeHook(command), descriptor: ClaudeSettingsMerge.mergeDescriptor))
    }

    /// Every rv before this one started Python on each command.
    @Test func claudesPlainPythonCommandIsOursAndOutdated() {
        let plain = SettingsMergePolicy.hookCommand(rvPath: rv, interpreter: interpreter, adapterPath: adapter)
        let descriptor = ClaudeSettingsMerge.mergeDescriptor
        #expect(SettingsMergePolicy.matchesCurrentCommand(claudeHook(plain), descriptor: descriptor))
        #expect(SettingsMergePolicy.matchesCurrentHook(claudeHook(plain), descriptor: descriptor) == false)
    }

    /// The second half is what stops a command when rv is missing or
    /// crashed, so a command without all of it is not rv's.
    @Test(arguments: [
        "/r hook --host claude --adapter /py /c/rv-guard.py",
        "/r hook --host claude --adapter /py /c/rv-guard.py || true",
        "/r hook --host claude --adapter /py /c/rv-guard.py || /py -I -S /c/rv-guard.py",
        "/r hook --host claude --adapter /py /c/rv-guard.py || /py -I -S /other/rv-guard.py \"$?\"",
        "/r hook --host claude --adapter /py /c/rv-guard.py || /py -I -S /c/rv-guard.py \"$?\"; true",
        "/r hook --host claude --adapter /py /c/rv-guard.py; /py -I -S /c/rv-guard.py \"$?\"",
    ])
    func anEditedAskIsNotOurs(_ edited: String) {
        #expect(AdapterCommand.parse(Substring(edited)) == nil)
        #expect(AdapterCommand.parse("/r hook --host claude --adapter /py /c/rv-guard.py || /py -I -S /c/rv-guard.py \"$?\"") != nil)
    }

    @Test func codexAndCursorBakeTheInterpreterAndQuoteTheAdapter() {
        #expect(CodexHooksMerge.hookCommand(interpreter: "/usr/bin/python3", adapterPath: "/h x/.codex/hooks/rv-guard.py")
            == "\(adapterLauncher)/usr/bin/python3 -I -S '/h x/.codex/hooks/rv-guard.py'")
        #expect(CursorHooksMerge.hookCommand(interpreter: "/usr/bin/python3", adapterPath: "/h x/.cursor/hooks/rv-guard.py")
            == "\(adapterLauncher)/usr/bin/python3 -I -S '/h x/.cursor/hooks/rv-guard.py'")
        #expect(CodexHooksMerge.adapterPath(in: "\(adapterLauncher)/usr/bin/python3 -I -S '/h x/.codex/hooks/rv-guard.py'")
            == "/h x/.codex/hooks/rv-guard.py")
        #expect(CodexHooksMerge.adapterPath(in: "python3 '/h x/.codex/hooks/rv-guard.py'")
            == "/h x/.codex/hooks/rv-guard.py")
    }

    @Test func cursorKeepsFailClosed() {
        let entry = CursorHooksMerge.hookEntry(interpreter: "/usr/bin/python3", adapterPath: "/h/.cursor/hooks/rv-guard.py")
        #expect(entry.failClosed == true)
    }

    @Test(arguments: [
        "RV_BINARY=/Users/a b/.local/bin/rv python3 /Users/a b/.claude/hooks/rv-guard.py",
        "RV_BINARY='/Users/a b/.local/bin/rv' python3 '/Users/a b/.claude/hooks/rv-guard.py'",
    ])
    func earlierPathCommandIsOursAndOutdated(_ legacy: String) {
        let hook = claudeHook(legacy)
        let descriptor = ClaudeSettingsMerge.mergeDescriptor
        #expect(SettingsMergePolicy.matchesCurrentCommand(hook, descriptor: descriptor))
        #expect(SettingsMergePolicy.matchesCurrentHook(hook, descriptor: descriptor) == false)
        #expect(ClaudeSettingsMerge.bakedRvPath(in: legacy) == rv)
        #expect(SettingsMergePolicy.bakedInterpreter(in: legacy) == nil)
    }

    @Test(arguments: [
        "RV_BINARY=/r /usr/bin/python3 /c/.claude/hooks/rv-guard.py",
        "RV_BINARY=/r python3 -I -S /c/.claude/hooks/rv-guard.py",
        "RV_BINARY=/r /usr/bin/python3 -I /c/.claude/hooks/rv-guard.py",
        "RV_BINARY=/r /usr/bin/python3 -S -I /c/.claude/hooks/rv-guard.py",
    ])
    func otherInterpreterFormsAreNotOurs(_ command: String) {
        let hook = claudeHook(command)
        #expect(SettingsMergePolicy.matchesCurrentCommand(hook, descriptor: ClaudeSettingsMerge.mergeDescriptor) == false)
        #expect(CodexHooksMerge.isCurrentCommand(
            String(command.dropFirst("RV_BINARY=/r ".count)), adapterPath: "/c/.claude/hooks/rv-guard.py") == false)
    }

    @Test func setupInAHomeWithASpaceWritesARunnableClaudeHook() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv quoted \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try makeExecutable(root.appendingPathComponent("rvd"))
        let layout = OwnedPaths(home: try #require(HomeDirectory(validating: root.path)))
        try FileManager.default.createDirectory(atPath: layout.claudeDirectory, withIntermediateDirectories: true)
        let rvPath = root.path + "/.local/bin/rv"
        let outcome = SetupRun.setup(env(home: root, launchctl: RecordingLaunchctl(), rvPath: rvPath))
        #expect(outcome.exitCode == 0, "\(outcome.stderr)")
        let settings = try String(contentsOfFile: layout.claudeSettings, encoding: .utf8)
        #expect(settings.contains(
            "RV_BINARY='\(rvPath)' \(adapterLauncher)'\(rvPath)' hook --host claude --adapter /usr/bin/python3 '"))
        #expect(settings.contains(
            " || \(adapterLauncher)/usr/bin/python3 -I -S '\(root.path)/.claude/hooks/rv-guard.py' "))
    }

    private func claudeHook(_ command: String) -> JSONValue {
        .object([
            "type": .string("command"),
            "command": .string(command),
            "timeout": .number(Double(ClaudeSettingsMerge.mergeDescriptor.timeout)),
        ])
    }
}
