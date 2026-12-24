import Foundation
import RVDomain
import RVFileStore

/// Read-only probe for a rebase, or a `git am`, that git has under way.
enum GitRebaseProbe {
    static func rebaseInProgress(cwd: WorkingDirectory?) -> Bool {
        guard let cwd else { return false }
        guard let root = FilesystemLiveProbe.discoverRepositoryRoot(from: cwd.rawValue) else {
            return false
        }
        guard let gitdir = GitLiveProbe.resolvedGitDir(repoRoot: root.rawValue) else {
            return false
        }
        return holdsRebase(gitdir + "/rebase-merge")
            || holdsRebase(gitdir + "/rebase-apply")
            || holdsPatches(gitdir + "/rebase-apply")
    }

    /// The commits every rebase writes down before it touches a file: where
    /// it began and what it goes onto. The folder by itself proves nothing,
    /// any command can make one.
    private static func holdsRebase(_ folder: String) -> Bool {
        ["orig-head", "onto"].allSatisfy { isCommit(in: folder + "/" + $0) }
    }

    /// `git am`: its marker, and the commit it goes back to.
    private static func holdsPatches(_ folder: String) -> Bool {
        text(folder + "/applying") != nil && isCommit(in: folder + "/abort-safety")
    }

    private static func isCommit(in path: String) -> Bool {
        guard let id = text(path) else { return false }
        return (id.utf8.count == 40 || id.utf8.count == 64) && id.allSatisfy(\.isHexDigit)
    }

    private static func text(_ path: String) -> String? {
        readRegularFile(URL(fileURLWithPath: path), limit: 4_096)
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}
