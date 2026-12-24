import Foundation
import RVDomain

/// The shell Claude Code runs an agent's commands in.
///
/// The build its installer sets up has no search tool. `grep` there is a
/// function that runs a search of Claude Code's own, `ugrep --ignore-files`:
/// `grep -rn KEY .` passes over every file a `.gitignore` names, and a `.env`
/// usually is one. In the build npm sets up `grep` is the system's, and
/// prints them.
enum ClaudeShell {
    /// Claude Code writes down what its shell knows for each session, and
    /// removes that when the session ends. rv can't tell which file is this
    /// session's, so every one there must have the function.
    static func hasOwnGrep(home: HomePath) -> Bool {
        let folder = home.rawValue + "/.claude/shell-snapshots"
        let files: [FolderEntry]
        do {
            files = try FolderEntry.all(in: folder).filter { $0.kind == .file }
        } catch {
            // swallow: with nothing to read, `grep` counts as the system's, which stops more.
            return false
        }
        return files.isEmpty == false && files.allSatisfy { file in
            SecretFolderLook.text(of: folder + "/" + file.name).map(definesOwnGrep) ?? false
        }
    }

    /// The last definition is the one in force.
    static func definesOwnGrep(_ snapshot: String) -> Bool {
        let parts = ("\n" + snapshot).components(separatedBy: "\nfunction grep {\n")
        guard parts.count > 1, let body = parts.last?.components(separatedBy: "\n}").first else { return false }
        return body.contains("ugrep ") && body.contains(" --ignore-files ")
    }
}
