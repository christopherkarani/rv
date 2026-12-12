#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// Where `rv unlock CODE --always` lets a command run: the git repository
/// the stop came from. rvd and the CLI find it the same way, from the
/// stop's working directory, so the exception's folder is the one the
/// agent's later calls report.
public enum AlwaysAllowScope {
    /// The nearest folder at or above `cwd` holding a `.git` folder or a
    /// `.git` file (a worktree), walked without resolving links so the path
    /// reads like the agent's own working directory. Nil when there is none,
    /// when the `.git` is a link or anything else, or when the repository
    /// would be `/` or the home folder itself: "this repo" must never mean
    /// every folder on the machine or in the home.
    public static func repositoryRoot(of cwd: WorkingDirectory, home: String?) -> String? {
        let start = URL(fileURLWithPath: cwd.rawValue).standardized.path
        guard start.hasPrefix("/") else { return nil }
        var path = start
        while true {
            var info = stat()
            let marker = path == "/" ? "/.git" : path + "/.git"
            if lstat(marker, &info) == 0 {
                let kind = info.st_mode & S_IFMT
                guard kind == S_IFDIR || kind == S_IFREG else { return nil }
                return usable(path, home: home) ? path : nil
            }
            if path == "/" { return nil }
            path = (path as NSString).deletingLastPathComponent
            if path.isEmpty { return nil }
        }
    }

    private static func usable(_ root: String, home: String?) -> Bool {
        guard root != "/" else { return false }
        if let home, home.isEmpty == false {
            let homePath = URL(fileURLWithPath: home).standardized.path
            if root == homePath { return false }
        }
        return true
    }

    /// `~/code/app` for a repo under `home`, else the path itself.
    public static func shown(_ repo: String, home: String?) -> String {
        guard let home, home.isEmpty == false else { return repo }
        let homePath = URL(fileURLWithPath: home).standardized.path
        if repo == homePath { return "~" }
        let prefix = homePath.hasSuffix("/") ? homePath : homePath + "/"
        guard repo.hasPrefix(prefix) else { return repo }
        return "~/" + repo.dropFirst(prefix.count)
    }
}

extension AllowOncePromptText {
    /// The owner's prompt for `rv unlock CODE --always`: the whole command,
    /// the repo it will always run in and the folder it stopped in, escaped
    /// and never cut. Nil when any does not fit, and nothing is prompted.
    public static func alwaysReason(
        command: String, cwd: WorkingDirectory, repo: String, ruleID: RuleID?, code: String? = nil
    ) -> String? {
        let shownCommand = DisplayedText.approvalField(command)
        let shownCwd = DisplayedText.approvalField(cwd.rawValue)
        let shownRepo = DisplayedText.approvalField(repo)
        guard shownCommand.unicodeScalars.count <= maxCommandScalars,
            shownCwd.unicodeScalars.count <= maxCwdScalars,
            shownRepo.unicodeScalars.count <= maxCwdScalars
        else { return nil }
        let tags = [
            "stopped in \(shownCwd)",
            ruleID.map { "rule \(DisplayedText.approvalField($0.rawValue))" },
            code.map { "code \(DisplayedText.approvalField($0))" },
        ].compactMap { $0 }
        return "always allow \"\(shownCommand)\" in the repo \(shownRepo) (\(tags.joined(separator: ", ")))"
    }
}
