import Foundation

/// Adds the committed changes of a live SQLite database's `-wal` file to
/// the bytes of its main file, as SQLite itself does on open. A running
/// host keeps its newest rows only there until a checkpoint.
///
/// Reads bytes and never opens the database: opening it would touch the
/// host's own files.
enum ScanWALOverlay {
    /// The page size and committed pages of one WAL.
    private struct Committed {
        var pageSize: Int
        var pageCount: Int
        /// Page number (from 1) to the offset of its newest bytes.
        var pages: [Int: Int]
    }

    private static let headerSize = 32
    private static let frameHeaderSize = 24

    /// `data` with `<path>-wal` applied. A WAL that exists but can't be
    /// used is a warning, never a silent miss. `data` that is not a SQLite
    /// database is returned unchanged.
    static func applied(
        to data: Data,
        path: String,
        maxBytes: Int64,
        fileManager: FileManager
    ) -> (data: Data, warning: ScanWarning?) {
        let walPath = path + "-wal"
        guard data.starts(with: ScanSQLiteEngine.sqliteHeader),
              fileManager.fileExists(atPath: walPath)
        else { return (data, nil) }

        guard let attributes = try? fileManager.attributesOfItem(atPath: walPath),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value
        else { return (data, warning(walPath, "rv could not read it")) }
        if size == 0 { return (data, nil) }
        guard size <= maxBytes else {
            return (data, warning(walPath, "it is over \(maxBytes) bytes"))
        }
        guard let wal = fileManager.contents(atPath: walPath) else {
            return (data, warning(walPath, "rv could not read it"))
        }

        let bytes = [UInt8](wal)
        // No valid header, or no finished transaction: SQLite ignores the
        // file too, so nothing was missed.
        guard let committed = committedPages(bytes) else { return (data, nil) }
        var image = [UInt8](data)
        // Every page past the main file's end has a frame, so a larger
        // count is damage, not data.
        guard image.count >= 100,
              pageSize(ofDatabase: image) == committed.pageSize,
              committed.pageCount * committed.pageSize <= image.count + bytes.count
        else { return (data, warning(walPath, "it does not match the database")) }

        let total = committed.pageCount * committed.pageSize
        if image.count > total {
            image.removeSubrange(total...)
        } else {
            image.append(contentsOf: repeatElement(0, count: total - image.count))
        }
        for (page, offset) in committed.pages where page <= committed.pageCount {
            let start = (page - 1) * committed.pageSize
            image.replaceSubrange(
                start ..< start + committed.pageSize,
                with: bytes[offset ..< offset + committed.pageSize])
        }
        return (Data(image), nil)
    }

    private static func warning(_ path: String, _ why: String) -> ScanWarning {
        ScanWarning(code: "io.wal", message: "Newest commands in \(path) were not scanned: \(why)")
    }

    private static func pageSize(ofDatabase image: [UInt8]) -> Int {
        let stored = Int(image[16]) << 8 | Int(image[17])
        return stored == 1 ? 65_536 : stored
    }

    /// The pages of every finished transaction, or nil when there is none.
    private static func committedPages(_ wal: [UInt8]) -> Committed? {
        guard wal.count >= headerSize else { return nil }
        let bigEndianSums: Bool
        switch word(wal, 0) {
        case 0x377F_0682: bigEndianSums = false
        case 0x377F_0683: bigEndianSums = true
        default: return nil
        }
        let pageSize = Int(word(wal, 8))
        guard (512 ... 65_536).contains(pageSize), pageSize.nonzeroBitCount == 1 else { return nil }
        let salts = (word(wal, 16), word(wal, 20))
        var sums: (UInt32, UInt32) = (0, 0)
        addChecksum(wal, 0 ..< 24, bigEndian: bigEndianSums, to: &sums)
        guard sums == (word(wal, 24), word(wal, 28)) else { return nil }

        var committed: Committed?
        var pages: [Int: Int] = [:]
        var frame = headerSize
        while frame + frameHeaderSize + pageSize <= wal.count {
            let page = frame + frameHeaderSize
            let number = Int(word(wal, frame))
            // Frames past the last reset keep the old salts: not ours.
            guard number > 0, salts == (word(wal, frame + 8), word(wal, frame + 12)) else { break }
            addChecksum(wal, frame ..< frame + 8, bigEndian: bigEndianSums, to: &sums)
            addChecksum(wal, page ..< page + pageSize, bigEndian: bigEndianSums, to: &sums)
            guard sums == (word(wal, frame + 16), word(wal, frame + 20)) else { break }
            pages[number] = page
            let sizeAfterCommit = Int(word(wal, frame + 4))
            if sizeAfterCommit > 0 {
                committed = Committed(pageSize: pageSize, pageCount: sizeAfterCommit, pages: pages)
            }
            frame = page + pageSize
        }
        return committed
    }

    private static func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }

    /// SQLite's WAL checksum over whole pairs of words.
    private static func addChecksum(
        _ bytes: [UInt8], _ range: Range<Int>, bigEndian: Bool, to sums: inout (UInt32, UInt32)
    ) {
        for at in stride(from: range.lowerBound, to: range.upperBound, by: 8) {
            let first = word(bytes, at)
            let second = word(bytes, at + 4)
            sums.0 &+= (bigEndian ? first : first.byteSwapped) &+ sums.1
            sums.1 &+= (bigEndian ? second : second.byteSwapped) &+ sums.0
        }
    }
}
