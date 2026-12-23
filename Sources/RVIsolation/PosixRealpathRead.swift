#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// `realpath` off the caller. `.stopped` is the copy clock, not a missing path.
/// The worker frees the buffer after the call returns, including when the
/// caller has already left.
enum PosixRealpathRead {
    case path(String)
    case unresolved
    case stopped
}

func posixRealpathRead(_ path: String) -> PosixRealpathRead {
    let target = path
    let resolved = diskImageValueWithinCopyClock { () -> String? in
        guard let resolved = target.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
    guard let resolved else { return .stopped }
    return resolved.map(PosixRealpathRead.path) ?? .unresolved
}

func posixRealpath(_ path: String) -> String? {
    if case let .path(text) = posixRealpathRead(path) { return text }
    return nil
}
