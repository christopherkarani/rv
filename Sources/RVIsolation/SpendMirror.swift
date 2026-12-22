import Foundation
import RVDomain
import Synchronization

/// What the box's agents spent, read from the steps mirrors the holders
/// keep on the Mac (``BoxStepsRecord``: `<state root>/steps/<box id>/`).
/// Each agent writes its own usage in its session log; the guest script
/// turns it into `use` rows (``BoxStepsWire``). rv never sits in a sign-in's
/// traffic. Read only.
///
/// One `SpendMirror` keeps what it read and reads only new bytes after,
/// so rvd can ask before every command: a mirror that did not change costs
/// one `stat`.
public final class SpendMirror: Sendable {
    private struct Log: Sendable {
        var offset = 0
        var size = 0
        var modified = 0.0
        var samples: [SpendSample] = []
        /// The last model a Codex log named: its token rows name none past
        /// a chunk's edge.
        var lastModel: String?
    }

    private struct State: Sendable {
        var logs: [String: Log] = [:]
    }

    public let stateRoot: String
    private let state = Mutex(State())

    public init(stateRoot: String) {
        self.stateRoot = stateRoot
    }

    public convenience init(home: String) {
        self.init(stateRoot: MicroVMHelper.stateRoot(home: home))
    }

    /// Every sample still in the mirrors (they keep a week), oldest log
    /// first. New bytes since the last call are read; a mirror the holder
    /// started over is read again from its start.
    public func samples() -> [SpendSample] {
        let steps = "\(stateRoot)/steps"
        let boxes = (try? FileManager.default.contentsOfDirectory(atPath: steps)) ?? [] // swallow: no boxes yet, nothing spent
        var found: [(path: String, log: BoxStepsLog, box: String, folder: String?)] = []
        for box in boxes.sorted() where box.hasPrefix(".") == false {
            let directory = "\(steps)/\(box)"
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] // swallow: an unreadable box adds nothing
            guard names.isEmpty == false else { continue }
            let folder = (try? String(contentsOfFile: "\(directory)/\(BoxStepsRecord.folderName)", encoding: .utf8))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
            for name in names.sorted() {
                guard let log = BoxStepsRecord.log(fileName: name) else { continue }
                found.append(("\(directory)/\(name)", log, box, folder))
            }
        }
        return state.withLock { state in
            var all: [SpendSample] = []
            var live = Set<String>()
            for entry in found {
                live.insert(entry.path)
                var log = state.logs[entry.path] ?? Log()
                read(entry.path, into: &log, agent: entry.log.agent, source: "\(entry.box)/\(entry.log.path)", folder: entry.folder)
                state.logs[entry.path] = log
                all += log.samples
            }
            state.logs = state.logs.filter { live.contains($0.key) }
            return all
        }
    }

    private func read(_ path: String, into log: inout Log, agent: BoxStepsLog.Agent, source: String, folder: String?) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path), // swallow: a mirror gone mid-read adds nothing
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = (attributes[.size] as? NSNumber)?.intValue
        else { return }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if size < log.offset { log = Log() }
        guard size > log.offset || modified != log.modified else { return }
        log.size = size
        log.modified = modified
        guard size > log.offset, let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(log.offset))
            guard let data = try handle.read(upToCount: size - log.offset), let end = data.lastIndex(of: 0x0A) else { return }
            let decoder = JSONDecoder()
            for line in data[data.startIndex...end].split(separator: 0x0A) {
                guard line.count < 4_096, let row = try? decoder.decode(UseRow.self, from: line), row.k == "use" // swallow: a row that isn't usage adds nothing
                else { continue }
                if let model = row.m { log.lastModel = model }
                let tokens = SpendTokens(input: row.i ?? 0, output: row.o ?? 0, cacheRead: row.cr ?? 0, cacheWrite: row.cw ?? 0)
                guard tokens.total > 0, let at = row.t else { continue }
                log.samples.append(SpendSample(
                    agent: agent.rawValue, project: folder, source: source, callID: row.id, at: at,
                    model: row.m ?? log.lastModel, tokens: tokens,
                    reportedCost: row.c.map(SpendMoney.init(micros:)), payer: Self.payer(agent)))
            }
            log.offset += (end - data.startIndex) + 1
        } catch {
            return
        }
    }

    /// Claude and Codex in the box sign in with the owner's plan; Pi runs
    /// on keys rv holds.
    static func payer(_ agent: BoxStepsLog.Agent) -> SpendPayer {
        switch agent {
        case .claude, .codex: .plan
        case .pi: .key
        }
    }

    private struct UseRow: Decodable {
        var k: String?
        var t: Double?
        var id: String?
        var m: String?
        var i: Int64?
        var o: Int64?
        var cr: Int64?
        var cw: Int64?
        var c: Int64?
    }
}
