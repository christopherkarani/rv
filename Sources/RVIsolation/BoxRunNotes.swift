#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Who is working in which box right now, for the lines that name them
/// ("claude is still working here · ttys004 · 41 min"), `rv box list` and
/// bare `rv`. Each boxed agent's `rv` process writes one note when its
/// agent starts and removes it when it ends; a note whose process is gone
/// is stale and is skipped (and pruned).
///
/// `<rv config>/box-runs/<pid>.json`, owner-only.
public struct BoxRunNote: Codable, Equatable, Sendable {
    public var project: String
    public var agent: String
    public var pid: Int32
    /// The terminal the agent runs in (`ttys004`), when it has one.
    public var tty: String?
    public var startedAt: Date

    public init(project: String, agent: String, pid: Int32, tty: String?, startedAt: Date) {
        self.project = project
        self.agent = agent
        self.pid = pid
        self.tty = tty
        self.startedAt = startedAt
    }

    /// The terminal at `descriptor`: `ttys004` on a Mac, `pts/4` on Linux.
    public static func terminal(_ descriptor: Int32) -> String? {
        ttyname(descriptor).map { name(ofTerminal: String(cString: $0)) }
    }

    static func name(ofTerminal path: String) -> String {
        path.hasPrefix("/dev/") ? String(path.dropFirst("/dev/".count)) : path
    }
}

public struct BoxRunNotes: Sendable {
    public let directory: URL

    public init(configDirectory: URL) {
        directory = configDirectory.appendingPathComponent("box-runs", isDirectory: true)
    }

    private func file(_ pid: Int32) -> URL { directory.appendingPathComponent("\(pid).json") }

    public func write(_ note: BoxRunNote) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder.landing.encode(note) else { return }
        try? data.write(to: file(note.pid), options: .atomic)
        _ = chmod(file(note.pid).path, 0o600)
    }

    public func remove(pid: Int32) {
        unlink(file(pid).path)
    }

    /// Notes whose process still runs, oldest first. Stale ones are removed.
    public func live() -> [BoxRunNote] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var notes: [BoxRunNote] = []
        for name in names where name.hasSuffix(".json") {
            guard let pid = Int32(name.dropLast(5)), pid > 0 else { continue }
            guard let data = BoxFileRead.contents(file(pid).path, limit: 64 << 10),
                let note = try? JSONDecoder.landing.decode(BoxRunNote.self, from: data), note.pid == pid
            else { continue }
            if kill(pid, 0) != 0, errno == ESRCH {
                remove(pid: pid)
                continue
            }
            notes.append(note)
        }
        return notes.sorted { $0.startedAt < $1.startedAt }
    }

    public func live(in project: String) -> [BoxRunNote] {
        live().filter { $0.project == project }
    }
}
