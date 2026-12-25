import Glibc
import RVBoxHost
import RVMicroVMCore

/// The names under one folder, a folder's own names in byte order.
///
/// Every step goes through the descriptor of the folder it is in and
/// follows no link, so whatever a name turns into meanwhile, nothing
/// outside the folder is read. Sockets, pipes and devices are left out:
/// they mean nothing to another machine.
final class TreeWalk {
    enum Kind: Equatable {
        case file
        case directory
        case link(target: [UInt8])
    }

    struct Entry {
        /// From the folder, without a leading or trailing slash.
        let path: [UInt8]
        let kind: Kind
        let info: stat
    }

    private struct Folder {
        let fd: Int32
        /// With its trailing slash; empty for the top.
        let path: [UInt8]
        /// Each ends in NUL.
        let names: [[CChar]]
        var next = 0
    }

    /// Each level holds a descriptor.
    static let maximumDepth = 200

    /// Leaves out what no box copy holds (``BoxGuestPlan/copySkippedFolders``).
    private let skipsBuildFolders: Bool
    private var folders: [Folder] = []

    init(_ folder: String, skipsBuildFolders: Bool = false) throws(TreeFailure) {
        self.skipsBuildFolders = skipsBuildFolders
        // unsafe: open gets the path as a C string that lives for the call.
        let fd = unsafe open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try enter(fd, path: [], shown: Array(folder.utf8))
    }

    deinit { folders.forEach { close($0.fd) } }

    /// Nil at the end. A folder comes before what it holds.
    func next() throws(TreeFailure) -> Entry? {
        while let folder = folders.last {
            guard folder.next < folder.names.count else {
                close(folder.fd)
                folders.removeLast()
                continue
            }
            folders[folders.count - 1].next += 1
            let name = folder.names[folder.next]
            let path = folder.path + Self.bytes(name)
            var info = stat()
            // unsafe: every name ends in NUL (``Folder/names``) and lives for
            // the call; fstatat fills the local `info`.
            guard unsafe fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw .unreadable(path, errno)
            }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                return Entry(path: path, kind: .file, info: info)
            case S_IFDIR:
                if leavesOut(name, in: folder) { continue }
                let fd = unsafe openat(folder.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                try enter(fd, path: path + [UInt8(ascii: "/")], shown: path)
                return Entry(path: path, kind: .directory, info: info)
            case S_IFLNK:
                return Entry(path: path, kind: .link(target: try target(of: name, in: folder, path)), info: info)
            default:
                continue
            }
        }
        return nil
    }

    /// The file `entry` names, which must be the last one ``next()`` gave.
    /// The caller closes it.
    func descriptor(for entry: Entry) throws(TreeFailure) -> Int32 {
        guard let folder = folders.last, folder.next > 0 else { throw .changed(entry.path) }
        // Without O_NONBLOCK a pipe put in the file's place would hang this.
        // unsafe: the name ends in NUL and lives for the call.
        let fd = unsafe openat(
            folder.fd, folder.names[folder.next - 1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw .unreadable(entry.path, errno) }
        return fd
    }

    private func enter(_ fd: Int32, path: [UInt8], shown: [UInt8]) throws(TreeFailure) {
        guard fd >= 0 else { throw .unreadable(shown, errno) }
        do throws(TreeFailure) {
            guard folders.count < Self.maximumDepth else { throw .tooDeep(shown) }
            folders.append(Folder(fd: fd, path: path, names: try Self.names(in: fd, shown)))
        } catch {
            close(fd)
            throw error
        }
    }

    /// Every name in the folder, each with its NUL, in byte order.
    private static func names(in folder: Int32, _ shown: [UInt8]) throws(TreeFailure) -> [[CChar]] {
        // Its own descriptor: closing the stream closes that.
        // unsafe: "." is a C string that lives for the call.
        let listed = unsafe openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listed >= 0 else { throw .unreadable(shown, errno) }
        // unsafe: the stream is this function's own until the defer closes it.
        guard let stream = unsafe fdopendir(listed) else {
            let code = errno
            close(listed)
            throw .unreadable(shown, code)
        }
        defer { unsafe closedir(stream) }
        var names: [[CChar]] = []
        while true {
            errno = 0
            guard let entry = unsafe readdir(stream) else {
                if errno == 0 { break }
                throw .unreadable(shown, errno)
            }
            // unsafe: readdir's entry is valid until the next readdir on this
            // stream, and the name is copied out before that.
            let name = unsafe withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                unsafe bytes.prefix { $0 != 0 }.map { CChar(bitPattern: $0) }
            }
            if name != [0x2e], name != [0x2e, 0x2e] { names.append(name + [0]) }
        }
        return names.sorted { bytes($0).lexicographicallyPrecedes(bytes($1)) }
    }

    /// The name without its NUL.
    private static func bytes(_ name: [CChar]) -> [UInt8] { name.dropLast().map { UInt8(bitPattern: $0) } }

    private func leavesOut(_ name: [CChar], in folder: Folder) -> Bool {
        guard skipsBuildFolders else { return false }
        return BoxGuestPlan.skipsInCopy(
            String(decoding: Self.bytes(name), as: UTF8.self), isDirectory: { true },
            hasSibling: { sibling in folder.names.contains { Self.bytes($0) == Array(sibling.utf8) } })
    }

    private func target(of name: [CChar], in folder: Folder, _ path: [UInt8]) throws(TreeFailure) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let size = buffer.count
        // unsafe: readlinkat writes at most `size` bytes, the local buffer's length.
        let count = unsafe readlinkat(folder.fd, name, &buffer, size)
        guard count > 0 else { throw .unreadable(path, errno) }
        guard count < size else { throw .unreadable(path, ENAMETOOLONG) }
        return buffer[..<count].map { UInt8(bitPattern: $0) }
    }
}

/// Why a folder could not be read whole. Its names can hold anything, so
/// they are made safe where they are shown.
enum TreeFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case unreadable([UInt8], Int32)
    case changed([UInt8])
    case tooDeep([UInt8])

    var description: String {
        switch self {
        case .unreadable(let path, let code): "cannot read \(Self.shown(path)): \(errorText(code))"
        case .changed(let path): "\(Self.shown(path)) changed while rv read it"
        case .tooDeep(let path): "\(Self.shown(path)) is nested too deeply"
        }
    }

    private static func shown(_ path: [UInt8]) -> String {
        BoxGuestInitOutput.printable(String(decoding: path, as: UTF8.self))
    }
}
