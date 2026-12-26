import Testing
@testable import RVEngine

/// A substitution that prints static text, as the second view spells it.
@Suite("Printed words")
struct PrintedWordsTests {
    @Test(arguments: [
        ("git branch `printf %s -D` feature", "git branch -D feature"),
        ("git branch $(printf -- -D) feature", "git branch -D feature"),
        ("git reset $(echo --hard)", "git reset --hard"),
        ("git reset --$(echo hard)", "git reset --hard"),
        (#"git branch "$(printf '%s\n' -D)" feature"#, "git branch -D feature"),
        (#"git branch "-$(echo D)" feature"#, "git branch -D feature"),
        ("git branch $(echo -D feature)", "git branch -D feature"),
        ("git clean $(printf '%s ' -f -d)", "git clean -f -d"),
        ("cat $(echo 'a;b')", "cat 'a;b'"),
    ])
    func written(command: String, plain: String) {
        let spelled = ShellPipeline.spellingResolution(of: command)
        #expect(spelled == .text(plain), "\(command.debugDescription): \(spelled)")
    }

    @Test(arguments: [
        "git branch $(date +%F)", "git branch $(cat name)", "cat $(echo $x)", "cat $(echo a | tr a b)",
        "cat $(printf '%d' 3)", "cat $(echo -e hi)", "cat $(echo hi > f)", "cat a$(echo b c)", "cat $x$(echo b)",
        "cat $(echo)",
        // bash prints the two characters, dash a line break.
        #"cat $(echo 'a\nb')"#,
        "echo $(echo a)",
    ])
    func leftAsWritten(command: String) {
        #expect(ShellPipeline.spellingResolution(of: command) == .none)
    }
}
