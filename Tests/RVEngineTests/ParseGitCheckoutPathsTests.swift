import Testing
import RVDomain
@testable import RVEngine

/// `git checkout <tree-ish> <paths>` and `git checkout .` overwrite working
/// tree files exactly like the `--` forms, so they parse as a discard.
@Suite("git checkout path forms")
struct ParseGitCheckoutPathsTests {
    @Test func treeIshWithPathsWithoutDashDiscards() {
        #expect(parseCheckout(["HEAD~3", "src/x"]) == .discardWorktree(pathspecs: ["src/x"], source: "HEAD~3"))
        #expect(parseCheckout(["main", "a", "b"]) == .discardWorktree(pathspecs: ["a", "b"], source: "main"))
        #expect(parseCheckout(["-q", "HEAD", "f"]) == .discardWorktree(pathspecs: ["f"], source: "HEAD"))
    }

    @Test func dotPathspecDiscards() {
        #expect(parseCheckout(["."]) == .discardWorktree(pathspecs: ["."], source: nil))
        #expect(parseCheckout(["./src"]) == .discardWorktree(pathspecs: ["./src"], source: nil))
        #expect(parseCheckout(["../x"]) == .discardWorktree(pathspecs: ["../x"], source: nil))
    }

    @Test func branchSwitchAndCreateAreUnchanged() {
        #expect(parseCheckout(["main"]) == nil)
        #expect(parseCheckout(["feature/x"]) == nil)
        #expect(parseCheckout(["-t", "origin/main"]) == nil)
        #expect(parseCheckout(["-b", "feature"]) == .createBranch(name: "feature", startPoint: nil, force: false))
        #expect(parseCheckout(["-b", "feature", "main"]) == .createBranch(name: "feature", startPoint: "main", force: false))
        #expect(parseCheckout(["-f", "main"]) == .switchBranch(name: "main", force: true))
    }

    /// The shell's redirects are not git's words: `2>&1` is never a path to
    /// discard, and a push with its output plumbed is still that push.
    @Test func shellRedirectsAreNotGitWords() {
        func action(_ command: String) -> GitAction? { analyzeGit(ShellCommand(rawValue: command)).gitAction }
        #expect(action("git checkout --detach FETCH_HEAD 2>&1") == nil)
        #expect(action("git checkout --detach origin/main 2>/dev/null") == nil)
        #expect(action("git checkout --detach origin/main >/dev/null 2>&1") == nil)
        #expect(action("git push -u origin feature 2>&1") == .push(remote: "origin", refspec: "feature", force: .none))
        #expect(action("git push origin feature>&2") == .push(remote: "origin", refspec: "feature", force: .none))
        #expect(action("git push origin feature 2> /tmp/push.log") == .push(remote: "origin", refspec: "feature", force: .none))
        // A discard keeps every path it names, and stays a discard.
        #expect(action("git checkout -- Package.resolved 2>/dev/null")
            == .discardWorktree(pathspecs: ["Package.resolved"], source: nil))
        #expect(action("git checkout -- . 2>&1") == .discardWorktree(pathspecs: ["."], source: nil))
        #expect(action("git checkout -- src/a.swift .>/dev/null")
            == .discardWorktree(pathspecs: ["src/a.swift", "."], source: nil))
        #expect(action("git push --force origin feature 2>&1") == .push(remote: "origin", refspec: "feature", force: .force))
        // The matching view has lost a quoted operator's quotes: whatever
        // is left of it, a discard stays a discard.
        if case .discardWorktree? = action("git checkout -- '2>&1'") {} else {
            Issue.record("a checkout of a quoted operator must stay a discard")
        }
    }
}
