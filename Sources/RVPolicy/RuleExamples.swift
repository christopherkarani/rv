import RVDomain
import Foundation

/// The commands a typed rule is tested on (`rv rule "…"`, F4): a few the
/// rule must cover and a few it must leave alone, chosen from the rule's
/// own predicate. Pure; `RuleProof` runs them through rv's analyzer.
public enum RuleExamples {
    public struct Set: Sendable, Equatable {
        /// Commands the rule must cover.
        public var covered: [String]
        /// Commands the rule must leave alone.
        public var untouched: [String]

        public init(covered: [String], untouched: [String]) {
            self.covered = covered
            self.untouched = untouched
        }
    }

    public static func examples(for predicate: PolicyPredicate) -> Set {
        switch predicate {
        case .gitPush(let force, let branch):
            return gitPush(force: force, branch: branch.map(concreteBranch))
        case .gitReset(let mode):
            switch mode {
            case .none:
                return Set(covered: ["git reset --hard", "git reset HEAD~1"], untouched: ["git status"])
            case .some(.soft):
                return Set(covered: ["git reset --soft HEAD~1"], untouched: ["git reset --hard", "git status"])
            case .some(let mode):
                return Set(
                    covered: ["git reset --\(mode.rawValue)", "git reset --\(mode.rawValue) HEAD~1"],
                    untouched: ["git reset --soft HEAD~1", "git status"])
            }
        case .gitClean(let force, let directories):
            var covered: [String]
            switch (force, directories) {
            case (_, .some(true)): covered = ["git clean -fd", "git clean -f -d"]
            case (_, .some(false)): covered = ["git clean -f"]
            case (_, .none): covered = ["git clean -f", "git clean -fd"]
            }
            var untouched = ["git status"]
            if force == true { untouched.insert("git clean -n", at: 0) }
            if directories == true { untouched.insert("git clean -f", at: 0) }
            if directories == false { untouched.insert("git clean -fd", at: 0) }
            return Set(covered: covered, untouched: untouched)
        case .gitDiscardWorktree(let pathspec):
            let path = pathspec ?? "src/app.swift"
            return Set(
                covered: ["git restore \(path)", "git checkout -- \(path)"],
                untouched: ["git restore --staged \(path)", "git status"])
        case .filesystemDelete(let recursive, let force):
            switch (recursive, force) {
            case (.some(true), .some(true)):
                return Set(covered: ["rm -rf build", "rm -r -f build"], untouched: ["rm notes.txt", "ls build"])
            case (.some(true), _):
                return Set(covered: ["rm -r build", "rm -rf build"], untouched: ["rm notes.txt", "ls build"])
            case (_, .some(true)):
                return Set(covered: ["rm -f notes.txt", "rm -rf build"], untouched: ["rm notes.txt", "ls build"])
            default:
                return Set(covered: ["rm notes.txt", "rm -rf build"], untouched: ["ls build"])
            }
        case .filesystemMove:
            return Set(covered: ["mv notes.txt old.txt"], untouched: ["cp notes.txt old.txt"])
        case .command(let words):
            let command = words.joined(separator: " ")
            let program = words.first ?? ""
            return Set(
                covered: [command, "\(command) my-app"],
                untouched: words.count > 1 ? ["\(program) --help", "echo '\(command)'"] : ["echo '\(command)'"])
        }
    }

    /// The arrow between a command and what it is aimed at in rv's rule
    /// words (`git push --force → main`): data, not a next step (those
    /// lead with `>`).
    public static let towards = "→"

    /// What the rule covers, in rv's words: `git push --force → main`.
    public static func covers(_ predicate: PolicyPredicate) -> String {
        switch predicate {
        case .gitPush(let force, let branch):
            let flag: String
            switch force {
            case .any, .exactly(.none): flag = ""
            case .exactly(.force): flag = " --force"
            case .exactly(.forceWithLease): flag = " --force-with-lease"
            }
            return "git push\(flag)" + (branch.map { " \(towards) \($0)" } ?? "")
        case .gitReset(let mode):
            return "git reset" + (mode.map { " --\($0.rawValue)" } ?? "")
        case .gitClean(let force, let directories):
            let flags = (force == true ? "f" : "") + (directories == true ? "d" : "")
            return "git clean" + (flags.isEmpty ? "" : " -\(flags)")
        case .gitDiscardWorktree(let pathspec):
            return "git restore " + (pathspec ?? "(any file)")
        case .filesystemDelete(let recursive, let force):
            let flags = (recursive == true ? "r" : "") + (force == true ? "f" : "")
            return "rm" + (flags.isEmpty ? "" : " -\(flags)")
        case .filesystemMove:
            return "mv"
        case .command(let words):
            return words.joined(separator: " ")
        }
    }

    private static func gitPush(force: GitPushForceConstraint, branch: String?) -> Set {
        let target = branch ?? "main"
        let other = target == "feature/login" ? "feature/x" : "feature/login"
        switch force {
        case .exactly(.force):
            let untouchedBranch = branch == nil ? [] : ["git push --force origin \(other)"]
            return Set(
                covered: ["git push --force origin \(target)", "git push -f origin HEAD:\(target)"],
                untouched: untouchedBranch + ["git push origin \(target)"])
        case .exactly(.forceWithLease):
            let untouchedBranch = branch == nil ? [] : ["git push --force-with-lease origin \(other)"]
            return Set(
                covered: ["git push --force-with-lease origin \(target)"],
                untouched: untouchedBranch + ["git push origin \(target)"])
        case .exactly(.none):
            return Set(
                covered: ["git push origin \(target)", "git push origin HEAD:\(target)"],
                untouched: branch == nil ? ["git fetch origin"] : ["git push origin \(other)"])
        case .any:
            return Set(
                covered: ["git push origin \(target)", "git push --force origin \(target)"],
                untouched: branch == nil ? ["git fetch origin"] : ["git push origin \(other)"])
        }
    }

    /// A branch pattern as one real branch name (`release/*` → `release/v2`).
    private static func concreteBranch(_ pattern: String) -> String {
        pattern.replacingOccurrences(of: "*", with: "v2")
    }
}
