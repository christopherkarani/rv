import RVDomain
import RVEngine
import Testing

/// `rv run -- CMD` is judged as CMD typed alone: what stops alone stops
/// behind it, and what only looks like a stop does not.
@Suite("Lines behind rv run")
struct RVRunLineTests {
    static let forms = ["rv run -- ", "rv run ", "rv run --secret TOKEN -- ", "~/.local/bin/rv run --all -- "]

    /// Each stopped behind `rv run` when only its first word was hidden:
    /// the text is a message, a pattern or a file's contents.
    static let everyday: [String] = DynamicHeadTests.everyday.filter { $0.hasPrefix("d=") == false } + [
        "git commit -m 'undo git reset --hard'",
        "echo 'git push --force'",
        "rg -n 'rm -rf' Sources",
        "git log --grep='git reset --hard' --oneline",
        "cat <<'EOF' > notes.md\ngit reset --hard\nEOF",
        "python3 -c \"print('git reset --hard')\"",
        "npm test && git status",
        "find . -name .env",
        "npx eslint . --ext .ts,.tsx",
    ]

    static let stopped: [String] = [
        "git push --force",
        "git reset --hard",
        "rm -rf ~",
        "sh -c 'git reset --hard'",
        "bash <<'EOF'\ngit reset --hard\nEOF",
        "echo 'git reset --hard' | sh",
        "git status && git reset --hard",
        "git status; rv run -- git reset --hard",
        "echo \"$(git reset --hard)\"",
        "$X git reset --hard",
    ]

    @Test(arguments: everyday)
    func whatRunsAloneRuns(command: String) throws {
        try sameAsAlone(command, runs: true)
    }

    @Test(arguments: stopped)
    func whatStopsAloneStops(command: String) throws {
        try sameAsAlone(command, runs: false)
    }

    /// The parts of a line `rv run` does not start keep their own reading.
    @Test(
        arguments: [
            "rv run -- git status && git reset --hard",
            "git reset --hard; rv run -- git status",
            "echo ok | rv run -- sh -c 'git reset --hard'",
            "rv run --secret $NAME -- git reset --hard",
            "rv run --secret \"$NAME\" -- git reset --hard",
            "rv run $OPTIONS git reset --hard",
            "./rv run -- git reset --hard",
            "rv --plain run -- git reset --hard",
            "sudo rv run -- git reset --hard",
        ])
    func otherLinesStop(line: String) throws {
        let result = try SubstitutionBodyTests.door(StressHarness.dayOne(), line)
        #expect(result.decision != .allow, "\(line.debugDescription)")
    }

    private func sameAsAlone(_ command: String, runs: Bool) throws {
        let harness = try StressHarness.dayOne()
        let alone = try SubstitutionBodyTests.door(harness, command)
        #expect((alone.decision == .allow) == runs, "\(command.debugDescription), alone")
        for form in Self.forms {
            let behind = try SubstitutionBodyTests.door(harness, form + command)
            #expect((behind.decision == .allow) == runs, "\((form + command).debugDescription)")
        }
    }
}
