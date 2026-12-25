#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// What a git index says is staged, apart from what it remembers of the files
/// on disk (their times, inodes and sizes).
///
/// Git writes its index again when it has only looked: `git status` notes the
/// new times. In a project that stays in use while a box is open, that is no
/// change of anyone's, though every byte count and time says it is one.
enum GitIndex {
    /// A repository with half a million files has one of about 60 MB.
    static let largest = 128 << 20

    /// Whether `relative` is where git keeps an index: a repository's own, a
    /// submodule's, or another checkout's.
    static func isIndex(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/")
        guard parts.last == "index", let git = parts.lastIndex(of: ".git") else { return false }
        let inside = parts[(git + 1)...].dropLast()
        return inside.isEmpty || (inside.count > 1 && ["modules", "worktrees"].contains(inside.first))
    }

    /// A digest of every name, its mode, its content's id, and its flags. Nil
    /// for anything rv can't read as an index, a split one too: then only its
    /// bytes say whether it changed.
    static func digest(_ bytes: [UInt8]) -> String? {
        guard let staged = staged(bytes, idLength: 20) ?? staged(bytes, idLength: 32) else { return nil }
        return SHA256.hash(data: staged).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }

    /// The same, for the open file `descriptor`.
    static func digest(of descriptor: Int32) -> String? {
        guard lseek(descriptor, 0, SEEK_SET) == 0 else { return nil }
        return BoxFileRead.contents(descriptor: descriptor, limit: largest).flatMap { digest([UInt8]($0)) }
    }

    /// Nothing in an index says how long its ids are, but only the right
    /// length ends every entry, every extension and the file where they should.
    private static func staged(_ bytes: [UInt8], idLength: Int) -> [UInt8]? {
        var reader = Reader(bytes: bytes, end: bytes.count - idLength)
        guard reader.end > 12, reader.take(4)?.elementsEqual("DIRC".utf8) == true, let version = reader.number(),
            (2...4).contains(version), let count = reader.number(), count <= bytes.count / 62
        else { return nil }
        var staged: [UInt8] = []
        staged.reserveCapacity(bytes.count)
        var name: [UInt8] = []
        for _ in 0..<count {
            let start = reader.at
            // Times, device, inode; then the mode; then owner and size.
            guard reader.take(24) != nil, let mode = reader.take(4), reader.take(12) != nil,
                let id = reader.take(idLength), let flags = reader.take(2)
            else { return nil }
            staged += mode
            staged += id
            // Without the name's length, which the name tells.
            staged.append(flags[flags.startIndex] & 0xF0)
            if flags[flags.startIndex] & 0x40 != 0 {
                guard version > 2, let more = reader.take(2) else { return nil }
                staged += more
            }
            let previous = name
            if version == 4 {
                guard let drop = reader.offset(), drop <= name.count, let rest = reader.untilZero() else { return nil }
                name = name.dropLast(drop) + rest
            } else {
                guard let whole = reader.untilZero() else { return nil }
                name = Array(whole)
                // Entries are padded to 8 bytes; the name's own end is one.
                while (reader.at - start) % 8 != 0 {
                    guard reader.take(1)?.first == 0 else { return nil }
                }
            }
            guard name.isEmpty == false, previous.lexicographicallyPrecedes(name) || previous == name else { return nil }
            staged += name
            staged.append(0)
        }
        while reader.at < reader.end {
            // A small letter first: git must know it to read the index.
            guard let kind = reader.take(4), let first = kind.first, first < UInt8(ascii: "a") || kind.elementsEqual("sdir".utf8),
                let size = reader.number(), reader.take(size) != nil
            else { return nil }
        }
        return staged
    }

    private struct Reader {
        let bytes: [UInt8]
        let end: Int
        var at = 0

        init(bytes: [UInt8], end: Int) {
            self.bytes = bytes
            self.end = end
        }

        mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count >= 0, count <= end - at else { return nil }
            defer { at += count }
            return bytes[at..<(at + count)]
        }

        mutating func number() -> Int? {
            take(4).map { $0.reduce(0) { $0 << 8 | Int($1) } }
        }

        mutating func untilZero() -> ArraySlice<UInt8>? {
            guard at < end, let zero = bytes[at..<end].firstIndex(of: 0) else { return nil }
            defer { at = zero + 1 }
            return bytes[at..<zero]
        }

        /// The number git writes seven bits at a time, each step one more.
        mutating func offset() -> Int? {
            guard var byte = take(1)?.first else { return nil }
            var value = Int(byte & 0x7F)
            while byte & 0x80 != 0 {
                guard let next = take(1)?.first, value < 1 << 24 else { return nil }
                byte = next
                value = (value + 1) << 7 | Int(byte & 0x7F)
            }
            return value
        }
    }
}

/// What git keeps for itself and can do without: where a branch has been, the
/// last message, what the last fetch brought.
enum GitNotes {
    static func isNote(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/")
        guard let git = parts.lastIndex(of: ".git") else { return false }
        var inside = parts[(git + 1)...]
        if inside.first == "worktrees" { inside = inside.dropFirst(2) }
        guard let first = inside.first else { return false }
        return first == "logs" || (inside.count == 1 && ["COMMIT_EDITMSG", "FETCH_HEAD", "ORIG_HEAD", "gc.log"].contains(first))
    }
}
