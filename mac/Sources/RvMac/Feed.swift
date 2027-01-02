// What rv says, as `rv app feed` says it, and the changes between two of its
// lines, which the map draws as connections.

import Foundation
import Observation

// MARK: - The feed's words

struct FeedSnapshot: Decodable, Equatable {
    var feed: Int
    var now: String
    var boxes: [String]
    var needs: Needs?
    var jobs: [Job]
    var held: [Held]
    var keys: [KeyInfo]

    static let empty = FeedSnapshot(feed: 1, now: "", boxes: [], needs: nil, jobs: [], held: [], keys: [])
}

struct Needs: Decodable, Equatable {
    var who: String
    var todo: String
    var types: String
    var until: String
}

struct Job: Decodable, Equatable, Identifiable {
    var key: String
    var session: String
    var who: String
    var place: String
    var project: String?
    var in_box: Bool
    var open_box: String?
    var began: String
    var ended: String?
    var last: String
    var ask: String
    var says: String
    var answer: String
    var doing: String
    var outcome: String
    var waits: String?
    var asks: String
    var broke: Bool
    var tests: Tests?
    var commits: Int
    var pushes: Int
    var files: [Changed]
    var keys: [String]
    var key_uses: [KeyUse]
    var sites: [SiteCount]
    var steps: [Step]

    var id: String { key }
    var beganAt: Date { Stamp.date(began) }
    var lastAt: Date { Stamp.date(last) }
    var endedAt: Date? { ended.map(Stamp.date) }
    var isWorking: Bool { ended == nil && waits == nil }
    var stops: [Step] { steps.filter { $0.stop != nil } }
}

struct Tests: Decodable, Equatable {
    var passed: Bool
    var at: String
}

struct Changed: Decodable, Equatable, Hashable {
    var path: String
    var added: Int
    var removed: Int
}

struct KeyUse: Decodable, Equatable {
    var key: String
    var to: String
    var times: Int
}

struct SiteCount: Decodable, Equatable {
    var to: String
    var times: Int
}

struct Step: Decodable, Equatable, Identifiable {
    var id: String
    var at: String
    var until: String?
    var did: String
    var what: String
    var failed: Bool?
    var tests: Bool?
    var stop: Stop?
    var changes: [Changed]

    var atDate: Date { Stamp.date(at) }
}

struct Stop: Decodable, Equatable {
    var harm: String
    var safer: String
    var note: String
    var part: String
}

struct Held: Decodable, Equatable, Identifiable {
    var at: String?
    var host: String?
    var project: String
    var path: String
    var why: String
    var can_come: Bool
    var in_project: String
    var file: String

    var id: String { file }
}

struct KeyInfo: Decodable, Equatable, Identifiable {
    var name: String
    var sites: [String]
    var test: Bool

    var id: String { name }
}

enum Stamp {
    private static let whole: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// rv writes up to nine digits after the second; Foundation reads none.
    static func date(_ text: String) -> Date {
        var main = text
        var fraction = 0.0
        if let dot = text.firstIndex(of: "."), let end = text.lastIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }), end > dot {
            let digits = text[text.index(after: dot)..<end]
            fraction = Double("0." + digits) ?? 0
            main = String(text[..<dot]) + String(text[end...])
        }
        return (whole.date(from: main) ?? .distantPast).addingTimeInterval(fraction)
    }
}

// MARK: - What moved between two lines

/// A connection worth drawing: from a box, through rv, to a site.
struct Movement: Identifiable, Equatable {
    enum Kind: Equatable { case plain, key(String), stopped(String) }
    let id = UUID()
    let box: String
    let site: String
    let kind: Kind
    let born: Date
}

enum Diff {
    /// The most dots one change draws, so that a burst stays readable.
    static let most = 5

    static func movements(from old: FeedSnapshot, to new: FeedSnapshot, at now: Date) -> [Movement] {
        var out: [Movement] = []
        let before = Dictionary(old.jobs.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for job in new.jobs {
            let was = before[job.key]
            let box = Wall.boxKey(job)
            for site in job.sites {
                let had = was?.sites.first(where: { $0.to == site.to })?.times ?? 0
                for i in 0..<min(most, max(0, site.times - had)) {
                    out.append(Movement(box: box, site: site.to, kind: .plain, born: now.addingTimeInterval(Double(i) * 0.18)))
                }
            }
            for use in job.key_uses {
                let had = was?.key_uses.first(where: { $0.key == use.key && $0.to == use.to })?.times ?? 0
                for i in 0..<min(3, max(0, use.times - had)) {
                    out.append(Movement(box: box, site: use.to, kind: .key(use.key), born: now.addingTimeInterval(Double(i) * 0.3)))
                }
            }
            let known = Set(was?.steps.map(\.id) ?? [])
            for step in job.stops where !known.contains(step.id) && was != nil {
                out.append(Movement(box: box, site: "", kind: .stopped(step.what), born: now))
            }
        }
        return out
    }
}

// MARK: - The process

/// Runs `rv app feed` in a terminal of its own, because rv hands what the
/// person asked their agents only to a person. `script` gives it one.
@Observable
@MainActor
final class Feed {
    enum State: Equatable { case starting, live, noRv, failed(String) }

    private(set) var snapshot = FeedSnapshot.empty
    private(set) var state: State = .starting
    private(set) var movements: [Movement] = []
    private(set) var lastLine = Date.distantPast

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var buffer = Data()
    @ObservationIgnored private var restarts = 0

    func start() {
        guard process == nil else { return }
        guard let rv = Rv.binary else { state = .noRv; return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null", rv, "app", "feed"]
        process.environment = Rv.environment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            Task { @MainActor in self?.take(data) }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.ended() }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            state = .failed("rv could not start: \(error.localizedDescription)")
        }
    }

    func stop() {
        process?.terminate()
        process = nil
    }

    /// For pictures and tests: a feed that is not live.
    func load(_ snapshot: FeedSnapshot, movements: [Movement] = []) {
        self.snapshot = snapshot
        self.movements = movements
        state = .live
    }

    private func take(_ data: Data) {
        guard !data.isEmpty else { return }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0x0A) {
            var line = buffer[buffer.startIndex..<end]
            buffer.removeSubrange(buffer.startIndex...end)
            if line.last == 0x0D { line = line.dropLast() }
            guard line.first == UInt8(ascii: "{") else { continue }
            if let next = try? JSONDecoder().decode(FeedSnapshot.self, from: Data(line)) {
                let now = Date()
                if state == .live {
                    movements.append(contentsOf: Diff.movements(from: snapshot, to: next, at: now))
                }
                movements.removeAll { now.timeIntervalSince($0.born) > Wall.travel + 2 }
                snapshot = next
                state = .live
                lastLine = now
                restarts = 0
            } else if let said = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let message = said["message"] as? String {
                state = .failed(message)
            }
        }
    }

    private func ended() {
        process = nil
        if case .failed = state { return }
        restarts += 1
        guard restarts < 5 else { state = .failed("rv app feed keeps ending."); return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Double(restarts)))
            self.start()
        }
    }
}

/// Where rv is, and what its programs get to see.
enum Rv {
    static var binary: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.rv/bin/rv", "\(home)/.local/bin/rv"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The app's own world, without anything that marks an agent, so that rv
    /// knows a person started it.
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let marks = ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CODEX_THREAD_ID", "CODEX_SANDBOX", "CODEX_CI", "CURSOR_AGENT"]
        marks.forEach { env.removeValue(forKey: $0) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["PATH"] = "\(home)/.rv/bin:\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }

    static var environmentList: [String] {
        environment.map { "\($0.key)=\($0.value)" }
    }
}
