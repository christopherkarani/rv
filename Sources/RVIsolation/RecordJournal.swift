import Foundation
import RVFileStore

/// An append-only JSONL history of one record type. A record's properties
/// are its line's keys; dates are seconds since 1970.
enum RecordJournal<Record: Codable & Equatable & Sendable> {
    struct Read: Equatable, Sendable {
        var records: [Record]
        /// The last line is not a complete record. Earlier records are kept.
        var tornTrailing: Bool
        /// A non-trailing line could not be decoded. The sequence is not trustworthy.
        var interiorCorruption: Bool
    }

    enum Load: Equatable, Sendable {
        case missing
        case unreadable
        case decoded(Read)
    }

    static func append(_ record: Record, to url: URL) -> Result<Void, IsolationApplyError> {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        do {
            try JSONLAppendLog.append(encoder.encode(record) + [UInt8(ascii: "\n")], to: url)
            return .success(())
        } catch {
            return .failure(.sessionRecordFailed)
        }
    }

    /// Missing file is an empty history. A file that cannot be read is not.
    static func load(at url: URL) -> Load {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        // A directory is not readable as data, so it lands here too.
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        guard let text = String(data: data, encoding: .utf8) else {
            return .decoded(Read(records: [], tornTrailing: true, interiorCorruption: false))
        }
        return .decoded(decode(lines(text).lines))
    }

    static func records(at url: URL) -> [Record] {
        guard case .decoded(let read) = load(at: url) else { return [] }
        return read.records
    }

    /// Splits a log body into lines, dropping the empty element a trailing
    /// newline produces. Shared by `load` and compaction so the
    /// torn-vs-corrupt boundary cannot drift between readers and rewriters.
    static func lines(_ text: String) -> (lines: [String], endsWithNewline: Bool) {
        let endsWithNewline = text.hasSuffix("\n")
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if endsWithNewline, lines.last?.isEmpty == true { lines.removeLast() }
        return (lines, endsWithNewline)
    }

    static func lineDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    static func decodeLine(_ line: String, decoder: JSONDecoder) -> Record? {
        try? decoder.decode(Record.self, from: Data(line.utf8))
    }

    private static func decode(_ lines: [String]) -> Read {
        let decoder = lineDecoder()
        var read = Read(records: [], tornTrailing: false, interiorCorruption: false)
        for (index, line) in lines.enumerated() where line.isEmpty == false {
            if let record = decodeLine(line, decoder: decoder) {
                read.records.append(record)
            } else if index == lines.count - 1 {
                read.tornTrailing = true
            } else {
                read.interiorCorruption = true
            }
        }
        return read
    }
}

/// Where a journal's records go: a file, or a test's closure.
struct RecordJournalStore<Record: Codable & Equatable & Sendable>: Sendable {
    var append: @Sendable (Record) -> Result<Void, IsolationApplyError>
    /// File recovery reads. Nil when the home directory cannot be named.
    var file: URL?

    static func file(_ url: URL?) -> Self {
        Self(append: { record in
            url.map { RecordJournal.append(record, to: $0) } ?? .failure(.sessionRecordFailed)
        }, file: url)
    }
}
