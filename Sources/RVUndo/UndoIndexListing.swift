import Foundation

/// One entry of the index, as `git ls-files -s --debug -z` prints it.
struct UndoIndexEntry: Sendable, Equatable {
    var mode: String
    var object: String
    var stage: Int
    var path: String
    var mtimeSeconds: UInt32
    var mtimeNanoseconds: UInt32
    var size: UInt32
    var flags: UInt32

    /// `skip-worktree` and `intent-to-add`: the file is not expected in
    /// the working tree as the index has it, so a copy leaves it alone.
    static let leaveAlone: UInt32 = (1 << 30) | (1 << 29)

    var isFile: Bool { mode == "100644" || mode == "100755" }
    var isLink: Bool { mode == "120000" }
    /// The folders and the name in `path`, split at the bytes git splits at.
    var components: [String] { path.utf8.split(separator: UInt8(ascii: "/")).map { String(Substring($0)) } }
}

/// Reads `ls-files -s --debug -z`. Pure.
enum UndoIndexListing {
    /// The entries, or nil when the text is not in the shape git prints.
    /// Each entry is `<mode> <object> <stage>\t<path>\0` and then five
    /// `  key: value` lines (ctime, mtime, dev/ino, uid/gid, size/flags).
    /// Read byte by byte: a large repository has a hundred thousand
    /// entries, and the command waits for them.
    static func parse(_ data: Data, deadline: ContinuousClock.Instant? = nil) -> [UndoIndexEntry]? {
        var reader = Reader(bytes: [UInt8](data))
        var entries: [UndoIndexEntry] = []
        while reader.isAtEnd == false {
            if entries.count & 0x3FF == 0, let deadline, ContinuousClock.now >= deadline { return nil }
            guard let entry = reader.entry() else { return nil }
            entries.append(entry)
        }
        return entries
    }

    /// Every step returns nil (or false) at the first byte git would not
    /// have printed there.
    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        var isAtEnd: Bool { index >= bytes.count }

        mutating func entry() -> UndoIndexEntry? {
            guard let mode = word(), let object = word(), let stage = number(until: "\t"), let path = path(),
                skipLine("  ctime: "),
                skip("  mtime: "), let seconds = number(until: ":"), let nanoseconds = number(until: "\n"),
                skipLine("  dev: "), skipLine("  uid: "),
                skip("  size: "), let size = number(until: "\t"),
                skip("flags: "), let flags = number(until: "\n", base: 16)
            else { return nil }
            return UndoIndexEntry(
                mode: mode, object: object, stage: Int(stage), path: path, mtimeSeconds: seconds,
                mtimeNanoseconds: nanoseconds, size: size, flags: flags)
        }

        /// Printable ASCII up to a space, which is skipped.
        private mutating func word() -> String? {
            let start = index
            while index < bytes.count, bytes[index] > 0x20, bytes[index] < 0x7F { index += 1 }
            guard index > start, index < bytes.count, bytes[index] == 0x20 else { return nil }
            defer { index += 1 }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        /// Every byte up to the NUL, newlines too: `-z` quotes nothing.
        private mutating func path() -> String? {
            guard let end = bytes[index...].firstIndex(of: 0), end > index else { return nil }
            defer { index = end + 1 }
            return String(decoding: bytes[index..<end], as: UTF8.self)
        }

        private mutating func number(until end: Unicode.Scalar, base: UInt32 = 10) -> UInt32? {
            let start = index
            var value: UInt32 = 0
            while index < bytes.count, bytes[index] != UInt8(ascii: end) {
                let digit: UInt32
                switch bytes[index] {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(bytes[index] - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(bytes[index] - UInt8(ascii: "a")) + 10
                default: return nil
                }
                let (scaled, tooLarge) = value.multipliedReportingOverflow(by: base)
                let (sum, carried) = scaled.addingReportingOverflow(digit)
                guard digit < base, tooLarge == false, carried == false else { return nil }
                value = sum
                index += 1
            }
            guard index > start, index < bytes.count else { return nil }
            index += 1
            return value
        }

        private mutating func skip(_ text: StaticString) -> Bool {
            let count = text.utf8CodeUnitCount
            guard bytes.count - index >= count else { return false }
            let matches = text.withUTF8Buffer { wanted in
                for offset in 0..<count where bytes[index + offset] != wanted[offset] { return false }
                return true
            }
            index += count
            return matches
        }

        private mutating func skipLine(_ key: StaticString) -> Bool {
            guard skip(key), let newline = bytes[index...].firstIndex(of: 0x0A) else { return false }
            index = newline + 1
            return true
        }
    }
}
