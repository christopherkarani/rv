#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A file descriptor with one owner. It is closed exactly once, when the
/// value ends, on every path out of the scope that holds it.
///
/// `raw` is a loan for the length of a call. Do not store it, close it, or
/// return it; hand the value on, or call `release()` where a C API takes the
/// descriptor over (`fdopendir`).
package struct OwnedDescriptor: ~Copyable, Sendable {
    package private(set) var raw: Int32

    /// Nil when `raw` is negative, which is how `open` and friends fail.
    /// `errno` still holds the reason.
    package init?(_ raw: Int32) {
        guard raw >= 0 else { return nil }
        self.raw = raw
    }

    /// A second descriptor for the same open file, closed on `exec`.
    package init?(duplicating raw: Int32) {
        self.init(fcntl(raw, F_DUPFD_CLOEXEC, 0))
    }

    /// Moves the descriptor to a number at or above `floor`, so a later
    /// `dup2` onto a low number cannot land on it. False leaves it as it was.
    package mutating func relocate(above floor: Int32) -> Bool {
        relocateDescriptor(&raw, above: floor)
    }

    /// Gives the descriptor up without closing it.
    package consuming func release() -> Int32 {
        let raw = raw
        discard self
        return raw
    }

    /// Closes now and says whether the close succeeded, for a writer that
    /// must know its bytes landed.
    package consuming func close() -> Bool {
        closeDescriptor(release()) == 0
    }

    deinit { closeKeepingErrno(raw) }
}

/// Descriptors opened one inside the other, such as the directories down to
/// the entry a walk is at. The deepest is closed first.
package struct DescriptorStack: ~Copyable {
    private var open: [Int32] = []

    package init() {}

    package var count: Int { open.count }

    /// The descriptor at `depth`, on loan like `OwnedDescriptor.raw`.
    package subscript(depth: Int) -> Int32 { open[depth] }

    package mutating func push(_ descriptor: consuming OwnedDescriptor) {
        open.append(descriptor.release())
    }

    /// Closes everything below `depth` levels.
    package mutating func truncate(to depth: Int) {
        while open.count > depth { closeKeepingErrno(open.removeLast()) }
    }

    deinit {
        for descriptor in open.reversed() { closeKeepingErrno(descriptor) }
    }
}

/// A descriptor often ends on the way to a caller that reads why the call
/// before it failed, so closing never replaces `errno`.
private func closeKeepingErrno(_ descriptor: Int32) {
    let reason = errno
    _ = closeDescriptor(descriptor)
    errno = reason
}

/// The C `close`, which `OwnedDescriptor.close` hides inside the type.
private func closeDescriptor(_ descriptor: Int32) -> Int32 { close(descriptor) }
