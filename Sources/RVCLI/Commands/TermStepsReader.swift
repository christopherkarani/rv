#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolation
import RVTerm

/// Reads what the box holders kept of each agent's steps
/// (`BoxStepsRecord`: `~/.config/rv/microvm/steps/<box id>/`) into rv term,
/// a little at a time: only bytes new since the last read. Read only; the
/// holder writes and prunes.
struct TermStepsReader: Sendable {
    /// Rows kept per log; the oldest go first.
    static let rowLimit = 20_000
    /// The most read of a log the first time: its newest part.
    static let firstRead = 4 << 20

    private struct Log: Sendable {
        var offset = 0
        var rows: [String] = []
    }

    let stateRoot: String
    private var logs: [String: Log] = [:]
    private var boxes: [String: BoxProjectID] = [:]

    init(home: String) {
        stateRoot = MicroVMHelper.stateRoot(home: home)
    }

    init(stateRoot: String) {
        self.stateRoot = stateRoot
    }

    /// New rows of every project's logs into `state`; a project whose
    /// logs did not change keeps its steps as they are.
    mutating func refresh(_ state: inout TermState) {
        for project in Set(state.runLedger.facts.values.map(\.project)) {
            guard let id = box(for: project) else { continue }
            let directory = BoxStepsRecord.directory(stateRoot: stateRoot, project: id)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { continue }
            var changed = false
            var found: [(BoxStepsLog, String)] = []
            for name in names.sorted() {
                guard let log = BoxStepsRecord.log(fileName: name) else { continue }
                let path = "\(directory)/\(name)"
                found.append((log, path))
                if read(path) { changed = true }
            }
            guard changed else { continue }
            var steps: [TermStep] = []
            for (log, path) in found {
                steps += TermSteps.decode(
                    rows: logs[path]?.rows ?? [], agent: log.agent.rawValue, seat: log.seat, project: project)
            }
            state.setSteps(project: project, steps: steps)
        }
    }

    /// The box id of a project folder, as the box derives it.
    private mutating func box(for project: String) -> BoxProjectID? {
        if let known = boxes[project] { return known }
        guard project.hasPrefix("/") else { return nil }
        let canonical: String
        if let resolved = realpath(project, nil) {
            canonical = String(cString: resolved)
            free(resolved)
        } else {
            canonical = project
        }
        let id = BoxProjectIdentity.id(forCanonicalProject: canonical)
        boxes[project] = id
        return id
    }

    /// Reads what is new in one mirror; true when rows came. A mirror that
    /// shrank was started over by the holder.
    private mutating func read(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        let size = Int(info.st_size)
        var log = logs[path] ?? Log()
        if size < log.offset { log = Log() }
        guard size > log.offset, let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        var start = log.offset
        if start == 0, size > Self.firstRead { start = size - Self.firstRead }
        try? handle.seek(toOffset: UInt64(start))
        guard let data = try? handle.read(upToCount: size - start), let end = data.lastIndex(of: 0x0A) else {
            return false
        }
        var lines = data[data.startIndex...end].split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) }
        // A first read from the middle starts at a line's middle.
        if start > log.offset, lines.isEmpty == false { lines.removeFirst() }
        log.rows += lines.filter { $0.hasPrefix("{") }
        if log.rows.count > Self.rowLimit { log.rows.removeFirst(log.rows.count - Self.rowLimit) }
        log.offset = start + (end - data.startIndex) + 1
        logs[path] = log
        return true
    }
}
