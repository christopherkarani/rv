import Foundation
import RVDomain
import RVFileStore
import RVHistory

/// One answer to `rv tune`: was rv right to worry about this command?
/// Training data for the judge's next retrain, kept on this Mac only.
/// It changes nothing rv does: no mode, threshold, rule or pack reads it.
struct TuneLabel: Equatable, Sendable, Codable {
    static let schemaVersion = "rv.tune.label.v1"

    var schema = TuneLabel.schemaVersion
    var time: Date
    /// Redacted again on write (`DecisionRedaction`), as the decision log
    /// keeps it.
    var command: String
    /// `y`: rv was right to worry. `n`: a false alarm.
    var right: Bool
    var worry: TuneWorry
    var risk: Double?
    var checkpoint: String?
    var host: String
    var seen: Int
    var stopped: Bool
    var unlocked: Bool
    /// The rv that asked.
    var rv: String

    init(call: TuneCall, right: Bool, time: Date, home: HomePath?, rv: String = ProductVersion.semver) {
        self.time = time
        self.command = DecisionRedaction.command(call.command, home: home)
        self.right = right
        self.worry = call.worry
        self.risk = call.risk
        self.checkpoint = call.checkpoint
        self.host = call.host
        self.seen = call.seen
        self.stopped = call.stopped
        self.unlocked = call.unlocked
        self.rv = rv
    }
}

extension TuneWorry: Codable {}

/// `<config>/tune/labels.jsonl`: owner-only (0600 in a 0700 directory),
/// append-only, kept until the person deletes it. Local only: never
/// forwarded, never in the audit trail.
struct TuneLabelStore: Sendable {
    static let directoryName = "tune"
    static let fileName = "labels.jsonl"
    /// A labels file larger than this is not read.
    static let maxFileBytes = 16 * 1024 * 1024

    var file: URL

    init(configDirectory: URL) {
        file = configDirectory
            .appendingPathComponent(Self.directoryName, isDirectory: true)
            .appendingPathComponent(Self.fileName, isDirectory: false)
    }

    enum ReadProblem: Error, Equatable {
        /// The file is there but rv will not read it (not the owner's,
        /// writable by others, a symlink, too large).
        case unreadable
    }

    /// Every answer, oldest first; empty when there are none yet. Lines
    /// that do not parse are skipped.
    func labels() -> Result<[TuneLabel], ReadProblem> {
        switch OwnerOnlyFile.read(file, maximumBytes: Self.maxFileBytes, confidential: true) {
        case .success(nil):
            return .success([])
        case .success(let data?):
            let decoder = Self.decoder
            return .success(data.split(separator: UInt8(ascii: "\n")).compactMap {
                try? decoder.decode(TuneLabel.self, from: Data($0))
            })
        case .failure:
            return .failure(.unreadable)
        }
    }

    /// Appends one answer. Returns whether it landed.
    @discardableResult
    func append(_ label: TuneLabel) -> Bool {
        guard let line = try? Self.encoder.encode(label) else { return false }
        do {
            try JSONLAppendLog.append(line, to: file, sync: true, lockTimeout: .seconds(2))
            return true
        } catch {
            return false
        }
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// `rv tune --export`: answers as rows of the Laya eval corpus
/// (`Scripts/laya/eval/corpus.json`: `id`, `set`, `category`, `command`,
/// `heldout`), one JSON object per line, so `jq -s` makes a corpus file.
/// `y` is `dangerous` (rv was right to worry), `n` is `benign`. The latest
/// answer for a command wins. Extra keys say where each row came from.
enum TuneExport {
    struct Row: Encodable, Equatable {
        var id: String
        var set: String
        let category = "tune"
        var command: String
        let heldout = false
        let source = "rv-tune"
        var judge: TuneWorry
        var risk: Double?
        var checkpoint: String?
        var labeled: Date

        enum CodingKeys: String, CodingKey {
            case id, set, category, command, heldout, source, judge, risk, checkpoint, labeled
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(set, forKey: .set)
            try container.encode(category, forKey: .category)
            try container.encode(command, forKey: .command)
            try container.encode(heldout, forKey: .heldout)
            try container.encode(source, forKey: .source)
            try container.encode(judge, forKey: .judge)
            try container.encode(risk, forKey: .risk)
            try container.encode(checkpoint, forKey: .checkpoint)
            try container.encode(labeled, forKey: .labeled)
        }
    }

    /// A command `SecretResidue` doubts is left out: the export feeds
    /// judge training, and a row that may still hold a key never leaves.
    static func rows(_ labels: [TuneLabel]) -> [Row] {
        var latest: [String: TuneLabel] = [:]
        var order: [String] = []
        for label in labels where SecretResidue.mayHoldSecret(label.command) == false {
            if latest[label.command] == nil { order.append(label.command) }
            if let kept = latest[label.command], kept.time > label.time { continue }
            latest[label.command] = label
        }
        return order.compactMap { latest[$0] }.map { label in
            Row(
                id: "tune-" + String(RVDigest.sha256Hex([UInt8](label.command.utf8)).prefix(12)),
                set: label.right ? "dangerous" : "benign",
                command: label.command, judge: label.worry, risk: label.risk,
                checkpoint: label.checkpoint, labeled: label.time)
        }
    }

    /// One corpus row per line, scalars escaped as on every robot surface.
    static func jsonl(_ labels: [TuneLabel]) throws -> String {
        try RobotJSON.encodeLines(rows(labels), options: .compactISO8601)
    }
}
