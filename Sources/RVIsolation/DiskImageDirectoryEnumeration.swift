#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore
import Synchronization

func directoryReadMayContinue(_ mayContinue: Bool) -> Bool {
    mayContinue
}

#if canImport(Darwin)
private typealias DirectoryStream = UnsafeMutablePointer<DIR>
#else
private typealias DirectoryStream = OpaquePointer
#endif

/// A `DIR` opened on a clocked worker, carried back to the caller by its
/// address, as a descriptor is carried by its number. One thread uses it at
/// a time: the caller hands it to one clocked `readdir` and waits. After a
/// clock stop it is leaked, never closed, because the worker may still be
/// inside `readdir` or `fdopendir` with it.
private struct DirectoryAddress: Sendable {
    private let bits: UInt

    init(_ stream: DirectoryStream) {
        bits = UInt(bitPattern: stream)
    }

    /// Never nil: an address is built only from an open stream.
    var stream: DirectoryStream? {
        DirectoryStream(bitPattern: bits)
    }
}

/// One finished `readdir`.
private enum DirectoryEntryRead: Sendable {
    case name(String)
    /// The end of the stream; `errno` was non-zero when the read failed.
    case end(errno: Int32)
}

/// `readdir` stops while detach time is still left. A partial listing is
/// not a snapshot: the caller fails the copy instead of publishing it.
/// Each `readdir` runs off the caller and returns at the copy clock even
/// when the call itself does not.
func readDirectoryNamesStoppingForDetachReserve(
    _ path: String,
    mayContinue: () -> Bool
) -> [String]? {
    if directoryReadMayContinue(mayContinue()) == false { return nil }
    // A stop leaks a stream that opens late (the default `abandoned`).
    let opened = diskImageValueWithinCopyClock { () -> DirectoryAddress? in
        path.withCString { opendir($0) }.map(DirectoryAddress.init)
    }
    guard let opened, let dir = opened else { return nil }
    return readDirectoryEntries(dir, mayContinue: mayContinue)
}

/// Same stop, on a directory fd. `fdopendir` takes a duplicate over, so the
/// caller's fd stays open. The duplicate is taken on the caller.
func readDirectoryNames(
    _ dirfd: Int32,
    mayContinue: () -> Bool
) -> [String]? {
    if directoryReadMayContinue(mayContinue()) == false { return nil }
    let opened = diskImageValueWithinCopyClock(duplicating: dirfd) { copy -> DirectoryAddress? in
        guard lseek(copy, 0, SEEK_SET) >= 0,
            let own = OwnedDescriptor(diskImageDuplicateDescriptor(copy)),
            let dir = fdopendir(own.raw)
        else { return nil }
        // `closedir` closes it.
        _ = own.release()
        return DirectoryAddress(dir)
    }
    guard let opened, let dir = opened else { return nil }
    return readDirectoryEntries(dir, mayContinue: mayContinue)
}

/// Reads `dir` to its end and closes it. A clock stop leaks it instead.
private func readDirectoryEntries(
    _ dir: DirectoryAddress,
    mayContinue: () -> Bool
) -> [String]? {
    var names: [String] = []
    while true {
        if directoryReadMayContinue(mayContinue()) == false {
            if let stream = dir.stream { closedir(stream) }
            return nil
        }
        let read = diskImageValueWithinCopyClock { () -> DirectoryEntryRead in
            errno = 0
            guard let stream = dir.stream else { return .end(errno: EBADF) }
            guard let entry = readdir(stream) else { return .end(errno: errno) }
            return .name(directoryEntryName(entry))
        }
        switch read {
        case nil:
            return nil
        case .end(let err)?:
            if let stream = dir.stream { closedir(stream) }
            return err == 0 ? names : nil
        case .name(let name)?:
            if name != ".", name != ".." {
                names.append(name)
            }
        }
    }
}

private func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String {
    withUnsafePointer(to: &entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: 1024) {
            String(cString: $0)
        }
    }
}
