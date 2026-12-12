import Testing
import RVDomain
@testable import RVEngine

/// How rv reads shell text: a separator glued to a word ends the command,
/// a piece of a quoted word is no command head, and stream plumbing is no
/// git argument.
@Suite("Command reading")
struct CommandReadingTests {
    private let repo = FilesystemAnalysisContext(
        workingDirectory: WorkingDirectory(validating: "/repo"),
        repositoryRoot: RepositoryRoot(validating: "/repo")
    )

    private func actions(_ raw: String) -> [FilesystemAction] {
        directoryTrackedFilesystemActions(ShellCommand(rawValue: raw), context: repo)
    }

    private func writes(_ raw: String) -> [FilesystemAction] {
        actions(raw).filter { if case .read = $0 { return false } else { return true } }
    }

    @Test(
        "a glued separator reads like a spaced one",
        arguments: [
            ("cd /a; grep -n 'x|y' f", "cd /a ; grep -n 'x|y' f"),
            ("ls /a; grep -n 'x|y' f", "ls /a ; grep -n 'x|y' f"),
            ("true&& grep -n 'x|y' f", "true && grep -n 'x|y' f"),
            ("cat a| grep -E 'x|y'", "cat a | grep -E 'x|y'"),
            ("cd /a;grep -n 'x|y' f", "cd /a ; grep -n 'x|y' f"),
        ]
    )
    func gluedSeparator(glued: String, spaced: String) {
        let view = Normalize.matchingView(of: glued).rawValue
        #expect(view.contains("x|y") == false, "\(glued) -> \(view)")
        #expect(view.contains("grep"))
        #expect(Normalize.matchingView(of: spaced).rawValue.contains("x|y") == false)
    }

    @Test("a redirect inside a quoted pattern writes nothing")
    func quotedArrowIsNoRedirect() {
        #expect(writes(#"cd /repo/Sources; grep -rn "any \w*\|: (\w.*) -> " a.swift | head -15"#).isEmpty)
        #expect(writes(#"cd /repo/Sources; grep -nE ': Bool|\w+\?' a.swift | head -20"#).isEmpty)
    }

    @Test(
        "a piece of a quoted word is no dynamic command",
        arguments: [
            #"gh run list --json name --jq '.[]|"\(.createdAt[:16]) \(.name)"'"#,
            #"gh run view 1 --json jobs --jq '[.jobs[]|.conclusion]|group_by(.)|map("\(.[0]):\(length)")'"#,
            #"python3 find.py every.txt 'a\.b' 'c|d.{0,40}(e|f)'"#,
            #"python3 find.py every.txt '156|commit.{0,10}wait' > /repo/out.txt"#,
            #"G=gui/$(id -u)"#,
            #"f=$(ls -d *x*)/y.jsonl"#,
            #"swift test --filter "A.Box|B.Work[s]pace""#,
        ]
    )
    func quotedPieceIsNoCommand(raw: String) {
        let outside = writes(raw).flatMap(\.targets).filter { $0.scope == .outsideRepository }
        #expect(outside.isEmpty, "\(raw): \(outside.map(\.apparent))")
    }

    @Test(
        "a dynamic command head still fails closed",
        arguments: [
            "$CMD push", "$(echo git) push", "`echo git` push", "echo a; $CMD push",
            "echo a;$CMD push", "cat x | $CMD", "sh -c 'echo a; $CMD -o /x'",
            "sudo $CMD push", "[c]url -o /tmp/x http://h", "X=1 $(echo rm) -rf /tmp/x",
        ]
    )
    func dynamicHeadFailsClosed(raw: String) {
        let outside = writes(raw).flatMap(\.targets).filter { $0.scope == .outsideRepository }
        #expect(outside.isEmpty == false, "\(raw)")
    }

    @Test(
        "stream plumbing is no git argument",
        arguments: [
            ("git branch -d feature 2>&1", GitAction.deleteBranch(name: "feature", force: false)),
            ("git branch -d feature 2>/dev/null", GitAction.deleteBranch(name: "feature", force: false)),
            ("git branch -d feature 2> /dev/null", GitAction.deleteBranch(name: "feature", force: false)),
            ("git -C /repo branch -d feature >&2", GitAction.deleteBranch(name: "feature", force: false)),
            ("git branch -D feature 2>&1", GitAction.deleteBranch(name: "feature", force: true)),
        ]
    )
    func gitStreamPlumbing(raw: String, expected: GitAction) {
        #expect(analyzeGit(ShellCommand(rawValue: raw)) == .git(expected), "\(raw)")
    }

    @Test("a push behind stream plumbing still parses as a push")
    func pushStreamPlumbing() {
        guard case .git(.push(_, let refspec, _)) = analyzeGit(ShellCommand(rawValue: "git push -u origin feature 2>&1"))
        else {
            Issue.record("expected a push")
            return
        }
        #expect(refspec == "feature")
    }

    /// The redirect is the shell's, never a git word (`gitWords`); the file
    /// it writes is judged by the filesystem rules, not by the git parse.
    @Test("a redirect to a file is no git argument either")
    func gitFileRedirectIsNoGitWord() {
        #expect(analyzeGit(ShellCommand(rawValue: "git branch -d feature >&out.txt"))
            == .git(.deleteBranch(name: "feature", force: false)))
        #expect(analyzeGit(ShellCommand(rawValue: "git branch -d feature 2>&1x"))
            == .git(.deleteBranch(name: "feature", force: false)))
    }
}
