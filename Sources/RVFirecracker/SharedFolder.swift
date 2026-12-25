import CRVLinux
import Foundation
import Glibc
import RVBoxHost

/// Why a call failed, as `errno` has it: the guest's kernel takes the same
/// numbers.
struct FileFailure: Error, Equatable, Sendable {
    var code: Int32

    /// With no number, the one of the call that just failed.
    init(_ code: Int32 = errno) { self.code = code }
}

/// A descriptor that closes with its last user.
final class HeldDescriptor: Sendable {
    let number: Int32

    /// Takes over `number`; throws when it is a failed call's.
    init(_ number: Int32) throws(FileFailure) {
        guard number >= 0 else { throw FileFailure() }
        self.number = number
    }

    deinit { HostSocket.close(number) }
}

/// The host's side of a ``FolderShare``: one folder with files in it, and
/// folders that stay empty (programs lock with them). Every call takes the
/// open folder and a ``FuseName``, or a descriptor of what it is about, so
/// no path is ever walked twice.
struct SharedFolder {
    /// A file or folder the guest's kernel knows by number.
    private struct Known {
        /// Holds the inode, so its number means nothing else meanwhile.
        let handle: HeldDescriptor
        let identity: Identity
        let isFolder: Bool
        var lookups: UInt64
    }

    private struct Identity: Hashable {
        var device: UInt64
        var inode: UInt64
    }

    private struct OpenFile {
        let handle: HeldDescriptor
        let appends: Bool
    }

    private struct Entry {
        var name: String
        var inode: UInt64
        var isFolder: Bool
    }

    private let folder: HeldDescriptor
    private let device: UInt64
    private let limits: FolderShare.Limits
    private let owner: FuseOwner
    private var known: [FuseNode: Known] = [:]
    private var numbers: [Identity: FuseNode] = [:]
    private var files: [UInt64: OpenFile] = [:]
    private var listings: [UInt64: [Entry]] = [:]
    /// Numbers are never used twice.
    private var nextNumber = FuseNode.root.id + 1

    /// `path` must be a folder of this user's that nobody else may enter,
    /// and no link to one.
    static func open(
        _ path: String, limits: FolderShare.Limits, owner: FuseOwner
    ) -> Result<SharedFolder, FileFailure> {
        Result { () throws(FileFailure) in try SharedFolder(path, limits: limits, owner: owner) }
    }

    private init(_ path: String, limits: FolderShare.Limits, owner: FuseOwner) throws(FileFailure) {
        // unsafe: open gets the path as a C string that lives for the call.
        folder = try HeldDescriptor(unsafe Glibc.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let info = try Self.status(folder)
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw FileFailure(EACCES) }
        device = UInt64(info.st_dev)
        self.limits = limits
        self.owner = owner
    }

    // MARK: Requests

    mutating func perform(_ request: FuseRequest) throws(FileFailure) -> FuseAnswer {
        switch request.operation {
        case .lookup(let name):
            guard request.node == .root else { throw FileFailure(ENOENT) }
            return try entry(name)
        case .attributes:
            return .attributes(Self.attributes(try Self.status(handle(request.node))), owner)
        case .change(let changes):
            return try change(request.node, changes)
        case .makeFolder(let name):
            try requireRoom(in: request.node)
            // unsafe: mkdirat gets the name as a C string that lives for the call.
            guard unsafe mkdirat(folder.number, name.text, 0o700) == 0 else { throw FileFailure() }
            return try entry(name)
        case .remove(let name):
            return try remove(name, in: request.node, flags: 0)
        case .removeFolder(let name):
            return try remove(name, in: request.node, flags: AT_REMOVEDIR)
        case .rename(let old, let destination, let new, let replaces):
            guard request.node == .root, destination == .root else { throw FileFailure(EPERM) }
            // unsafe: both get the names as C strings that live for the call.
            let status = replaces
                ? unsafe renameat(folder.number, old.text, folder.number, new.text)
                : unsafe rv_linux_rename_new(folder.number, old.text, folder.number, new.text)
            guard status == 0 else { throw FileFailure() }
            return FuseAnswer()
        case .open(let flags):
            let node = try handle(request.node)
            guard request.node != .root, known[request.node]?.isFolder == false else { throw FileFailure(EISDIR) }
            let file = try Self.reopen(node, Self.openFlags(flags))
            return .opened(try keep(file, flags: flags))
        case .create(let name, let flags):
            return try create(name, in: request.node, flags: flags)
        case .read(let file, let offset, let count):
            return .data(try read(file, offset, min(count, FuseWire.maximumData)))
        case .write(let file, let offset, let bytes):
            return .written(try write(file, offset, bytes))
        case .sync(let file):
            guard let file = files[file] else { throw FileFailure(EBADF) }
            guard fsync(file.handle.number) == 0 else { throw FileFailure() }
            return FuseAnswer()
        case .close(let file):
            files[file] = nil
            return FuseAnswer()
        case .openFolder:
            _ = try handle(request.node)
            try requireFreeNumber()
            let number = takeNumber()
            listings[number] = try entries(of: request.node)
            return .opened(number)
        case .list(let file, let offset, let count):
            guard let entries = listings[file] else { throw FileFailure(EBADF) }
            return Self.page(entries, from: offset, limit: min(count, FuseWire.maximumData))
        case .syncFolder:
            guard fsync(folder.number) == 0 else { throw FileFailure() }
            return FuseAnswer()
        case .closeFolder(let file):
            listings[file] = nil
            return FuseAnswer()
        case .space:
            return .space(blocks: UInt64(limits.entries) * limits.fileBytes / 4096, files: UInt64(limits.entries))
        case .badName:
            throw FileFailure(EINVAL)
        case .notAFile:
            throw FileFailure(EPERM)
        case .other, .initialize, .forget, .interrupt:
            throw FileFailure(ENOSYS)
        }
    }

    mutating func forget(_ node: FuseNode, lookups: UInt64) {
        guard var one = known[node] else { return }
        guard one.lookups > lookups else {
            known[node] = nil
            numbers[one.identity] = nil
            return
        }
        one.lookups -= lookups
        known[node] = one
    }

    // MARK: Nodes

    private func handle(_ node: FuseNode) throws(FileFailure) -> HeldDescriptor {
        if node == .root { return folder }
        guard let one = known[node] else { throw FileFailure(ESTALE) }
        return one.handle
    }

    private mutating func lookUp(_ name: FuseName) throws(FileFailure) -> FuseNode {
        // unsafe: it gets the name as a C string that lives for the call.
        try remember(HeldDescriptor(unsafe rv_linux_file_handle(folder.number, name.text)))
    }

    /// The number of what `handle` holds, one lookup more. Links, devices,
    /// other users' files and other file systems are not there, for a guest.
    private mutating func remember(_ handle: HeldDescriptor) throws(FileFailure) -> FuseNode {
        let info = try Self.status(handle)
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR, info.st_uid == getuid(), UInt64(info.st_dev) == device else {
            throw FileFailure(ENOENT)
        }
        let identity = Identity(device: device, inode: UInt64(info.st_ino))
        if let node = numbers[identity] {
            known[node]?.lookups += 1
            return node
        }
        guard known.count < limits.nodes else { throw FileFailure(ENFILE) }
        let node = FuseNode(id: takeNumber())
        known[node] = Known(handle: handle, identity: identity, isFolder: kind == S_IFDIR, lookups: 1)
        numbers[identity] = node
        return node
    }

    private mutating func entry(_ name: FuseName) throws(FileFailure) -> FuseAnswer {
        let node = try lookUp(name)
        return .entry(node, Self.attributes(try Self.status(handle(node))), owner)
    }

    private mutating func takeNumber() -> UInt64 {
        defer { nextNumber += 1 }
        return nextNumber
    }

    // MARK: Files

    private mutating func create(
        _ name: FuseName, in node: FuseNode, flags: UInt32
    ) throws(FileFailure) -> FuseAnswer {
        guard node == .root else { throw FileFailure(EPERM) }
        try requireFreeNumber()
        let access = Self.openFlags(flags) | O_NOFOLLOW
        let isNew = flags & UInt32(O_EXCL) != 0
        // Another box may have made it since the guest looked.
        // unsafe: both get the name as a C string that lives for the call.
        var number = isNew ? -1 : unsafe openat(folder.number, name.text, access)
        if isNew || (number < 0 && errno == ENOENT) {
            try requireRoom(in: node)
            number = unsafe openat(folder.number, name.text, access | O_CREAT | O_EXCL, 0o600)
        }
        let file = try HeldDescriptor(number)
        let created = try remember(file)
        guard known[created]?.isFolder == false else { throw FileFailure(EISDIR) }
        if flags & UInt32(O_TRUNC) != 0, ftruncate(file.number, 0) != 0 { throw FileFailure() }
        let attributes = Self.attributes(try Self.status(file))
        return .created(created, attributes, owner, file: try keep(file, flags: flags))
    }

    private mutating func keep(_ file: HeldDescriptor, flags: UInt32) throws(FileFailure) -> UInt64 {
        try requireFreeNumber()
        let number = takeNumber()
        files[number] = OpenFile(handle: file, appends: flags & UInt32(O_APPEND) != 0)
        return number
    }

    private func read(_ file: UInt64, _ offset: UInt64, _ count: Int) throws(FileFailure) -> [UInt8] {
        guard let file = files[file] else { throw FileFailure(EBADF) }
        guard let offset = off_t(exactly: offset) else { throw FileFailure(EINVAL) }
        var bytes = [UInt8](repeating: 0, count: count)
        // unsafe: pread fills at most `raw.count` bytes of the local array.
        let got = bytes.withUnsafeMutableBytes { raw in
            unsafe pread(file.handle.number, raw.baseAddress, raw.count, offset)
        }
        guard got >= 0 else { throw FileFailure() }
        return Array(bytes.prefix(got))
    }

    private func write(_ file: UInt64, _ offset: UInt64, _ bytes: [UInt8]) throws(FileFailure) -> Int {
        guard let file = files[file] else { throw FileFailure(EBADF) }
        // The kernel puts what is appended at the end, whatever the offset.
        let start = file.appends ? UInt64(max(0, try Self.status(file.handle).st_size)) : offset
        let (end, overflow) = start.addingReportingOverflow(UInt64(bytes.count))
        guard overflow == false, end <= limits.fileBytes else { throw FileFailure(EFBIG) }
        // unsafe: pwrite reads exactly the array's own bytes.
        let count = bytes.withUnsafeBytes { raw in
            unsafe pwrite(file.handle.number, raw.baseAddress, raw.count, off_t(start))
        }
        guard count >= 0 else { throw FileFailure() }
        return count
    }

    private func change(_ node: FuseNode, _ changes: FuseRequest.Changes) throws(FileFailure) -> FuseAnswer {
        let handle = try handle(node)
        // A share has one owner and one mode, so there is nothing to change
        // there: programs that ask anyway (`chmod 600`) have what they want.
        if let size = changes.size {
            guard known[node]?.isFolder == false else { throw FileFailure(EISDIR) }
            guard size <= limits.fileBytes else { throw FileFailure(EFBIG) }
            let file = try Self.reopen(handle, O_WRONLY)
            guard ftruncate(file.number, off_t(size)) == 0 else { throw FileFailure() }
        }
        if changes.accessed != nil || changes.modified != nil {
            let times = [Self.time(changes.accessed), Self.time(changes.modified)]
            // unsafe: utimensat reads the two times and the path during the call.
            let status = times.withUnsafeBufferPointer { times in
                unsafe utimensat(AT_FDCWD, Self.path(handle), times.baseAddress, 0)
            }
            guard status == 0 else { throw FileFailure() }
        }
        return .attributes(Self.attributes(try Self.status(handle)), owner)
    }

    private func remove(_ name: FuseName, in node: FuseNode, flags: Int32) throws(FileFailure) -> FuseAnswer {
        guard node == .root else { throw FileFailure(EPERM) }
        // unsafe: unlinkat gets the name as a C string that lives for the call.
        guard unsafe unlinkat(folder.number, name.text, flags) == 0 else { throw FileFailure() }
        return FuseAnswer()
    }

    // MARK: Limits

    private func requireRoom(in node: FuseNode) throws(FileFailure) {
        guard node == .root else { throw FileFailure(EPERM) }
        guard try names().count < limits.entries else { throw FileFailure(ENOSPC) }
    }

    private func requireFreeNumber() throws(FileFailure) {
        guard files.count + listings.count < limits.open else { throw FileFailure(ENFILE) }
    }

    // MARK: Listing

    private func names() throws(FileFailure) -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: Self.path(folder)).sorted()
        } catch {
            throw FileFailure(EIO)
        }
    }

    private func entries(of node: FuseNode) throws(FileFailure) -> [Entry] {
        let own = UInt64(try Self.status(handle(node)).st_ino)
        let list = [".", ".."].map { Entry(name: $0, inode: own, isFolder: true) }
        guard node == .root else { return list }
        return list + (try names()).compactMap { name in
            var info = stat()
            // unsafe: fstatat gets the name as a C string and fills the local `info`.
            guard FuseName(name.utf8) != nil,
                unsafe fstatat(folder.number, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR
            else { return nil }
            return Entry(name: name, inode: UInt64(info.st_ino), isFolder: info.st_mode & S_IFMT == S_IFDIR)
        }
    }

    private static func page(_ entries: [Entry], from offset: UInt64, limit: Int) -> FuseAnswer {
        var answer = FuseAnswer()
        let first = Int(exactly: offset).map { min($0, entries.count) } ?? entries.count
        for (index, entry) in entries.enumerated().dropFirst(first) {
            let next = UInt64(index + 1)
            guard answer.add(name: entry.name, inode: entry.inode, isFolder: entry.isFolder, next: next, limit: limit)
            else { break }
        }
        return answer
    }

    // MARK: Calls

    /// How the guest may open a file: to read, to write, to append. Never
    /// held up by a pipe that stands where a file should.
    private static func openFlags(_ flags: UInt32) -> Int32 {
        Int32(truncatingIfNeeded: flags) & (O_ACCMODE | O_APPEND) | O_NONBLOCK | O_CLOEXEC
    }

    private static func path(_ handle: HeldDescriptor) -> String { "/proc/self/fd/\(handle.number)" }

    /// Opens exactly what `handle` holds, whatever its name is by now.
    private static func reopen(_ handle: HeldDescriptor, _ flags: Int32) throws(FileFailure) -> HeldDescriptor {
        // unsafe: open gets the path as a C string that lives for the call.
        try HeldDescriptor(unsafe Glibc.open(path(handle), flags | O_CLOEXEC))
    }

    private static func status(_ handle: HeldDescriptor) throws(FileFailure) -> stat {
        var info = stat()
        // unsafe: fstat fills the local `info`.
        guard unsafe fstat(handle.number, &info) == 0 else { throw FileFailure() }
        return info
    }

    private static func attributes(_ info: stat) -> FuseAttributes {
        FuseAttributes(
            inode: UInt64(info.st_ino), isFolder: info.st_mode & S_IFMT == S_IFDIR,
            size: UInt64(max(0, info.st_size)),
            accessed: (Int64(info.st_atim.tv_sec), Int64(info.st_atim.tv_nsec)),
            modified: (Int64(info.st_mtim.tv_sec), Int64(info.st_mtim.tv_nsec)),
            changed: (Int64(info.st_ctim.tv_sec), Int64(info.st_ctim.tv_nsec)))
    }

    /// `UTIME_NOW` and `UTIME_OMIT`, which are macros.
    private static func time(_ time: FuseTime?) -> timespec {
        switch time {
        case nil: timespec(tv_sec: 0, tv_nsec: (1 << 30) - 2)
        case .now?: timespec(tv_sec: 0, tv_nsec: (1 << 30) - 1)
        case .at(let seconds, let nanoseconds)?: timespec(tv_sec: Int(seconds), tv_nsec: Int(nanoseconds))
        }
    }
}
