#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Claude's own login (``BoxClaudeLogin``) seen from outside the boxes: is
/// one there, and take it away. Everything rv does about it on the host is
/// in this type. It looks at the name and deletes it; it never opens the
/// login.
package struct BoxClaudeSignIn: Sendable {
    package struct Failure: Error, Equatable, Sendable {
        package let path: String
        package let reason: String
    }

    private let file: String

    /// `stateRoot`: `~/.config/rv/microvm`.
    package init(stateRoot: String) {
        file = "\(BoxClaudeLogin.hostFolder(stateRoot: stateRoot))/\(BoxClaudeLogin.fileName)"
    }

    /// Whether Claude left a login: a regular file, by `lstat` alone. A
    /// link is not one.
    package var isSignedIn: Bool {
        var info = stat()
        return lstat(file, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Deletes the login, never what a link leads to. True when there was
    /// one. Every box reads the same file, so this signs all of them out.
    package func signOut() -> Result<Bool, Failure> {
        if unlink(file) == 0 { return .success(true) }
        if errno == ENOENT || errno == ENOTDIR { return .success(false) }
        return .failure(Failure(path: file, reason: String(cString: strerror(errno))))
    }
}
