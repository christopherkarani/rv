import Foundation
import Glibc
import RVBoxHost

/// A host folder as a tar stream for the guest's own `tar`: how files get
/// into a box, since Firecracker shares no folders.
///
/// It is made as the guest takes it, so a large project is never held in
/// memory. Files, folders and links keep their mode, their time in whole
/// seconds and their bytes; the owner becomes root. A file that changes
/// while it is read ends the stream with ``failure``, and what the guest
/// has by then must not be used: a file cut short in the box would come home
/// as the agent's edit.
actor TreeArchive {
    private struct OpenFile {
        let fd: Int32
        let path: [UInt8]
        let info: stat
        var left: Int
    }

    private static let chunk = 256 * 1024
    private static let block = 512

    private let walk: TreeWalk
    private var file: OpenFile?
    private var ended = false
    /// Set when the stream ended before the folder did.
    private(set) var failure: TreeFailure?

    init(_ folder: String, skipsBuildFolders: Bool = false) throws(TreeFailure) {
        walk = try TreeWalk(folder, skipsBuildFolders: skipsBuildFolders)
    }

    deinit { if let file { HostSocket.close(file.fd) } }

    /// The stream, for one reader.
    nonisolated var stream: AsyncStream<Data> { AsyncStream { await self.next() } }

    /// Nil at the end, and after a failure.
    func next() -> Data? {
        guard failure == nil else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(Self.chunk + Self.block)
        do throws(TreeFailure) {
            while out.count < Self.chunk, ended == false { try step(&out) }
        } catch {
            failure = error
            return nil
        }
        return out.isEmpty ? nil : Data(out)
    }

    private func step(_ out: inout [UInt8]) throws(TreeFailure) {
        if file != nil {
            try readFile(&out)
            return
        }
        guard let entry = try walk.next() else {
            out += [UInt8](repeating: 0, count: 2 * Self.block)
            ended = true
            return
        }
        switch entry.kind {
        case .directory:
            out += Self.header(entry.path + [UInt8(ascii: "/")], type: "5", entry.info)
        case .link(let target):
            out += Self.header(entry.path, type: "2", entry.info, link: target)
        case .file:
            let fd = try walk.descriptor(for: entry)
            var info = stat()
            // unsafe: fstat fills the local `info`.
            guard unsafe fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                HostSocket.close(fd)
                throw .changed(entry.path)
            }
            out += Self.header(entry.path, type: "0", info, size: Int(info.st_size))
            file = OpenFile(fd: fd, path: entry.path, info: info, left: Int(info.st_size))
        }
    }

    private func readFile(_ out: inout [UInt8]) throws(TreeFailure) {
        guard var current = file else { return }
        while current.left > 0 {
            var buffer = [UInt8](repeating: 0, count: min(current.left, Self.chunk))
            let count = readSome(current.fd, &buffer)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .unreadable(current.path, errno) }
            guard count > 0 else { throw .changed(current.path) }
            out += buffer[..<count]
            current.left -= count
            file = current
            if out.count >= Self.chunk { return }
        }
        var info = stat()
        // unsafe: fstat fills the local `info`.
        guard unsafe fstat(current.fd, &info) == 0, info.st_size == current.info.st_size,
            info.st_mtim.tv_sec == current.info.st_mtim.tv_sec, info.st_mtim.tv_nsec == current.info.st_mtim.tv_nsec
        else { throw .changed(current.path) }
        let past = Int(current.info.st_size) % Self.block
        if past > 0 { out += [UInt8](repeating: 0, count: Self.block - past) }
        HostSocket.close(current.fd)
        file = nil
    }

    // MARK: The format

    /// One POSIX (ustar) header, after a pax one when a value does not fit.
    static func header(
        _ path: [UInt8], type: Character, _ info: stat, size: Int = 0, link: [UInt8] = []
    ) -> [UInt8] {
        let time = Int(info.st_mtim.tv_sec)
        var records: [UInt8] = []
        if path.count > 100 { records += record("path", path) }
        if link.count > 100 { records += record("linkpath", link) }
        if size > largestOctal { records += record("size", Array(String(size).utf8)) }
        if (0...largestOctal).contains(time) == false { records += record("mtime", Array(String(time).utf8)) }
        var out: [UInt8] = []
        if records.isEmpty == false {
            out += block(Array("PaxHeaders/rv".utf8), type: "x", mode: 0o600, size: records.count, time: 0, link: [])
            out += records + [UInt8](repeating: 0, count: (block - records.count % block) % block)
        }
        return out + block(
            Array(path.prefix(100)), type: type, mode: Int(info.st_mode & 0o7777), size: min(size, largestOctal),
            time: min(max(time, 0), largestOctal), link: Array(link.prefix(100)))
    }

    /// Eleven octal digits.
    private static let largestOctal = 0o77777777777

    private static func block(
        _ name: [UInt8], type: Character, mode: Int, size: Int, time: Int, link: [UInt8]
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: block)
        func put(_ bytes: [UInt8], at offset: Int) { out.replaceSubrange(offset..<offset + bytes.count, with: bytes) }
        func octal(_ value: Int, digits: Int) -> [UInt8] {
            let text = String(value, radix: 8)
            return Array((String(repeating: "0", count: digits - text.count) + text).utf8)
        }
        put(name, at: 0)
        put(octal(mode, digits: 7), at: 100)
        put(octal(0, digits: 7), at: 108)
        put(octal(0, digits: 7), at: 116)
        put(octal(size, digits: 11), at: 124)
        put(octal(time, digits: 11), at: 136)
        put(Array("        ".utf8), at: 148)
        put([type.asciiValue ?? 0], at: 156)
        put(link, at: 157)
        put(Array("ustar\0".utf8) + Array("00root".utf8), at: 257)
        put(Array("root".utf8), at: 297)
        let sum = out.reduce(0) { $0 + Int($1) }
        put(octal(sum, digits: 6) + [0], at: 148)
        return out
    }

    /// `<length> <key>=<value>\n`, where the length counts its own digits.
    private static func record(_ key: String, _ value: [UInt8]) -> [UInt8] {
        let rest = Array(" \(key)=".utf8) + value + [UInt8(ascii: "\n")]
        var length = rest.count + 1
        while String(length).utf8.count + rest.count != length { length = String(length).utf8.count + rest.count }
        return Array(String(length).utf8) + rest
    }
}

extension TreeWalk {
    /// What a copy of the folder takes on a disk, with room for the disk's
    /// own record of each name.
    static func bytes(in folder: String) throws(TreeFailure) -> UInt64 {
        let walk = try TreeWalk(folder, skipsBuildFolders: true)
        var total: UInt64 = 0
        while let entry = try walk.next() {
            total += 4096
            if entry.kind == .file { total += UInt64(max(entry.info.st_size, 0)) }
        }
        return total
    }
}
