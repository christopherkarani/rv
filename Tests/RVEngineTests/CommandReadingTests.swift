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
            // A quoted heredoc body is data to the reader.
            "cat > /repo/h.py <<'EOF'\nimport re\nX=re.compile(r'^(a|b)$'); $(x)\nEOF",
            #"for n in a b; do python3 -I -c "import json;print('$n',{k:round(v,1) for k,v in {}.items()})"; done"#,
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
            // A wrapper that runs its quoted word as shell: the word is code.
            "flock /tmp/l -c 'true; $(printf rm) -rf ~/Documents'",
            "watch -n1 'true; $(printf rm) -rf ~/Documents'",
            "script -qc 'true; $(printf rm) -rf ~/Documents' /dev/null",
            "tmux new-session -d 'true; $(printf rm) -rf ~/Documents'",
            "su -c 'true; $(printf rm) -rf ~/Documents'",
            "parallel ::: 'true; $(printf rm) -rf ~/Documents'",
            "entr -s 'true; $(printf rm) -rf ~/Documents'",
            "expect -c 'spawn sh -c {true; $(printf rm) -rf ~/Documents}'",
            "busybox sh -c 'true; $(printf rm) -rf ~/Documents'",
            "flock /tmp/l -c 'true; `printf rm` -rf ~/Documents'",
            "export R=rm; flock /tmp/l -c 'true; $R -rf ~/Documents'",
            #"python3 -c 'import os; os.system("true; $(printf rm) -rf ~/Documents")'"#,
            "sed -n '1e true; $(printf rm) -rf ~/Documents' f",
            "gh api x --paginate 'true; $(printf rm) -rf ~/Documents'",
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

    /// The view drops quotes, so a quoted `'>'` would read there as the
    /// shell's redirect and take the next word with it: git receives both.
    @Test(
        "a quoted redirect is a git word",
        arguments: [
            ("git clean '>' -fdx .", "git clean ."),
            ("git clean -d '>' -f .", "git clean -d ."),
            ("git clean 'x>' -fdx .", "git clean ."),
            (#"git clean "<" -ffdx ."#, "git clean ."),
            ("git reset '>' --hard", "git reset"),
            ("git push origin HEAD:main '>' --force", "git push origin HEAD:main"),
            (#"git push origin "x>" --mirror"#, "git push origin"),
        ]
    )
    func quotedRedirectIsGitWord(raw: String, misread: String) {
        let parsed = analyzeGit(ShellCommand(rawValue: raw))
        #expect(parsed != analyzeGit(ShellCommand(rawValue: misread)), "\(raw) read as \(misread)")
        let view = Normalize.matchingView(of: raw).rawValue
        let misreading = analyzeGit(ShellCommand(rawValue: misread)).gitAction
        #expect(parseGitSegments(view, raw: raw, context: .empty).contains { $0 == misreading } == false)
    }

    /// A quoted `<b>` in an earlier segment (a commit message's
    /// `<name@host>`) leaves a later segment's `2>&1` the shell's redirect;
    /// a quoted `'>'` in the same segment still makes every `>` a git word.
    @Test("a quoted angle in another segment leaves this segment's redirects alone")
    func quotedAngleElsewhere() {
        let raw = #"git commit -m "a <b@c>"; git checkout --detach 0123abc 2>&1 | tail -1"#
        let view = Normalize.matchingView(of: raw).rawValue
        let actions = parseGitSegments(view, raw: raw, context: .empty)
        #expect(actions.contains { $0.explainEffect == "working-tree discard" } == false, "\(actions)")
        let discard = #"git commit -m "a <b@c>"; git checkout -- . 2>&1"#
        let discardView = Normalize.matchingView(of: discard).rawValue
        #expect(parseGitSegments(discardView, raw: discard, context: .empty).contains {
            $0.explainEffect == "working-tree discard"
        })

        let same = #"git commit -m "x"; git clean '>' -fdx ."#
        let misreading = analyzeGit(ShellCommand(rawValue: "git clean .")).gitAction
        let sameView = Normalize.matchingView(of: same).rawValue
        #expect(parseGitSegments(sameView, raw: same, context: .empty).contains { $0 == misreading } == false)

        #expect(segmentPlumbingIsUnquoted("git checkout x 2>&1", quotedAngles: ["<b@c>"]))
        #expect(segmentPlumbingIsUnquoted("git clean > -fdx .", quotedAngles: [">"]) == false)
        #expect(segmentPlumbingIsUnquoted("git checkout x 2>&1", quotedAngles: nil) == false)
        #expect(quotedAnglePieces(#"git commit -m 'a"<b>'"#) == nil)
        #expect(quotedAnglePieces(#"git commit -m "a <b@c>" x"#) == ["<b@c>"])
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
