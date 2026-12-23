#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The shared loop that writes every byte to a descriptor: retries `EINTR`,
/// continues a short write, and reports any other failure. `errno` is the
/// failing write's. `JSONLAppendLog` keeps its own, because it ends a line
/// it could not finish.
package func writeAll(_ fd: Int32, _ bytes: RawSpan) -> Bool {
    var rest = bytes
    while rest.isEmpty == false {
        let count = rest.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return false }
        rest = rest.extracting(droppingFirst: count)
    }
    return true
}

package func writeAll(_ fd: Int32, _ bytes: some Sequence<UInt8>) -> Bool {
    let bytes = ContiguousArray(bytes)
    return writeAll(fd, bytes.span.bytes)
}

/// How a bounded descriptor copy ended.
package enum CopyEnd: Equatable, Sendable {
    case copied(Int)
    /// More than the caller's limit. What was read past it is not written.
    case tooLarge
    case failed(errno: Int32)
}

/// Copies `source` to its end into `output`, at most `limit` bytes.
package func copyAll(from source: Int32, to output: Int32, limit: Int = .max) -> CopyEnd {
    var buffer = ContiguousArray<UInt8>(repeating: 0, count: 65_536)
    var copied = 0
    while true {
        let count = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { return .failed(errno: errno) }
        if count == 0 { return .copied(copied) }
        copied += count
        guard copied <= limit else { return .tooLarge }
        guard writeAll(output, buffer.span.bytes.extracting(first: count)) else { return .failed(errno: errno) }
    }
}
