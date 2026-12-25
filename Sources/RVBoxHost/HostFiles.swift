#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore
import Synchronization

package struct SetupError: Error, CustomStringConvertible {
    package let description: String
    package init(_ description: String) { self.description = description }
}

/// One line to stderr, prefixed so it is distinguishable from guest output.
package func report(_ message: String) {
    // `write(contentsOf:)` throws on EPIPE; the legacy `write(_:)` raises an uncatchable NSException.
    try? FileHandle.standardError.write(contentsOf: Data("rv-microvm: \(message)\n".utf8))
}

/// Writes through a temporary name and renames, mode 0600.
package func writeAtomically(_ text: String, to path: String) throws {
    let staged = "\(path).\(getpid()).tmp"
    guard FileManager.default.createFile(atPath: staged, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
    else { throw SetupError("cannot write \(path)") }
    guard rename(staged, path) == 0 else {
        let reason = String(cString: strerror(errno))
        try? FileManager.default.removeItem(atPath: staged)
        throw SetupError("cannot write \(path): \(reason)")
    }
}

/// What the system calls `code`, for the end of a sentence.
package func errorText(_ code: Int32 = errno) -> String { String(cString: strerror(code)) }

/// A folder for the owner alone, made when missing.
package func makePrivateDirectory(_ path: String) throws {
    try FileManager.default.createDirectory(
        atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}

/// A 0700 directory of this user, not a link (made when missing).
package func makeOwnerOnlyDirectory(_ path: String) throws {
    try makePrivateDirectory(path)
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), chmod(path, 0o700) == 0
    else {
        throw SetupError("\(path) is not a private directory rv can share")
    }
}

/// A new folder for one VM's sockets (``RelayDirectories``); those of runs
/// that are gone go first.
package func makeRelayDirectory() throws -> String {
    RelayDirectories.sweep(in: RelayDirectories.parent, isAlive: { kill($0, 0) == 0 || errno != ESRCH })
    // `mkdir` takes no name that exists, a link's included.
    for _ in 0..<100 {
        let path = RelayDirectories.template(pid: getpid())
            .replacing("XXXXXX", with: String(UInt32.random(in: .min ... .max), radix: 36))
        if mkdir(path, 0o700) == 0 { return path }
        guard errno == EEXIST else { break }
    }
    throw SetupError("cannot create relay directory: \(errorText())")
}

/// Writes every byte or returns false (EPIPE included: SIGPIPE is ignored
/// and SO_NOSIGPIPE set).
package func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if written < 0, errno == EINTR { continue }
        guard written > 0 else { return false }
        offset += written
    }
    return true
}

/// One `read(2)` into the whole of `buffer`: 0 at the end, below 0 with
/// `errno` on a failure.
package func readSome(_ fd: Int32, _ buffer: inout [UInt8]) -> Int {
    buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
}

/// `vm.json` beside the project's disks. A missing or unreadable record is
/// a fresh one: the worst case is a second seed, which the guest's own
/// marker skips.
package enum BoxVMRecordFile {
    package static func read(_ layout: BoxProjectVMLayout) -> BoxVMRecord {
        guard let data = FileManager.default.contents(atPath: layout.stateFile),
            let record = try? JSONDecoder().decode(BoxVMRecord.self, from: data)
        else { return BoxVMRecord() }
        return record
    }

    package static func write(_ record: BoxVMRecord, _ layout: BoxProjectVMLayout) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? writeAtomically(String(decoding: data, as: UTF8.self), to: layout.stateFile)
    }

    /// Changes the record as it is now. One at a time in this process, the
    /// project's one holder: an answer about a port and what the box says
    /// about a sign-in must not undo each other.
    package static func update(_ layout: BoxProjectVMLayout, _ change: (inout BoxVMRecord) -> Void) {
        changing.withLock { _ in
            let before = read(layout)
            var record = before
            change(&record)
            if record != before { write(record, layout) }
        }
    }

    private static let changing = Mutex(())
}
