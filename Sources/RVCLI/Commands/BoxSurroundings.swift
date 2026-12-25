import RVDomain
import RVIsolation
import RVSecrets

/// A folder's `(st_dev, st_ino)`: the same folder under any spelling (a
/// symlink, a bind mount, the macOS Data volume's firmlinks).
struct FileIdentity: Hashable, Sendable {
    var device: UInt64
    var inode: UInt64
}

/// What the resolver reads from the machine. Production fills it from
/// the process and the file system; tests pass values.
struct BoxSurroundings {
    var host = BoxHost.mac
    /// Canonical current directory.
    var workingDirectory: String
    /// Canonical home directory from the passwd entry, never `$HOME`; nil
    /// when it cannot be found, and then no box starts.
    var home: String?
    /// Other spellings of home, such as `/System/Volumes/Data/Users/<me>`.
    var homeAliases: [String] = []
    /// The identity of a folder, or nil when it can't be read.
    var identity: (String) -> FileIdentity? = { _ in nil }
    /// Owner resource profiles (runtime-resources.json); `.empty` when none.
    var policy: RuntimeResourcePolicy
    /// secrets.json, to tell placeholders from copied values.
    var secrets: SecretsConfiguration = .empty
    /// Whether `<directory>/.git` exists (a directory, or a worktree's file).
    var hasGitEntry: (String) -> Bool
    /// An executable named `name` in the host PATH's absolute directories.
    var findOnPath: (String) -> BoxPathHit?
}
