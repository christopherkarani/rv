import Foundation
import RVFileStore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The owner is asked what comes home from a box (`rv opencode --workspace`
/// with boxed by default on), so nothing may land without them. While this
/// file is there, neither the workspace host nor an agent's exit lands the
/// box; `rv box done` and `rv box close` still do. It is written before the
/// question, so a Ctrl-C or a closed window counts as no answer, not a yes.
public struct BoxLandingHold: Sendable {
    let url: URL

    public init(configDirectory: URL, workspace: UUID) {
        url = configDirectory.appendingPathComponent("box-kept", isDirectory: true)
            .appendingPathComponent(workspace.uuidString, isDirectory: false)
    }

    /// False when it could not be written: then the box may still land.
    public func hold() -> Bool {
        OwnerOnlyFile.write(Data("kept in the box; rv box done brings it home\n".utf8), to: url)
    }

    public func release() {
        // unsafe: unlink gets the path as a C string for the call.
        _ = unsafe unlink(url.path)
    }

    /// Fails closed: a record rv can't look at counts as held.
    public var isHeld: Bool {
        var info = stat()
        // unsafe: lstat gets the path as a C string and the local `info`.
        if unsafe lstat(url.path, &info) == 0 { return true }
        return errno != ENOENT && errno != ENOTDIR
    }
}
