#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolation
import RVTerm

/// The last thing each agent in a box did, for `rv box list` at a person's
/// own terminal: the newest row of the logs the box holder keeps for rv
/// term (`BoxStepsRecord`). Read only, and only each log's end. Never
/// printed for an agent or a script.
struct BoxLastStep: Sendable {
    /// The most read of one log.
    static let tail = 64 << 10

    let stateRoot: String

    /// `boxes` with each running agent's last step.
    func fill(_ boxes: [BoxListing]) -> [BoxListing] {
        boxes.map { box in
            guard box.running.isEmpty == false, let id = BoxProjectIdentity.id(forCanonicalProject: box.project) else {
                return box
            }
            var box = box
            box.running = Self.named(box.running, steps: newest(project: box.project, id: id), now: Date())
            return box
        }
    }

    /// A step belongs to an agent when it is the only one of its name in
    /// the box and the step came after it started.
    static func named(_ running: [BoxEndRender.Other], steps: [TermStep], now: Date) -> [BoxEndRender.Other] {
        running.map { other in
            guard running.filter({ $0.agent == other.agent }).count == 1,
                let step = steps.filter({ $0.agent == other.agent }).max(by: { $0.time < $1.time }),
                // A few seconds' grace: the VM's clock and the Mac's differ.
                other.seconds.map({ step.time.timeIntervalSince(now) > -$0 - 5 }) ?? true
            else { return other }
            var other = other
            other.step = words(step)
            return other
        }
    }

    /// `npm test`, `editing BoxListing.swift`, `waiting for you`.
    static func words(_ step: TermStep) -> String {
        let name = step.subject.split(separator: "/").last.map(String.init) ?? step.subject
        switch step.kind {
        case .run, .tool: return step.subject.isEmpty ? "working" : step.subject
        case .edit, .write: return name.isEmpty ? "editing" : "editing " + name
        case .read: return name.isEmpty ? "reading" : "reading " + name
        case .search: return "searching"
        case .prompt, .said: return "thinking"
        case .end: return "waiting for you"
        }
    }

    private func newest(project: String, id: BoxProjectID) -> [TermStep] {
        let directory = BoxStepsRecord.directory(stateRoot: stateRoot, project: id)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return names.compactMap { name in
            guard let log = BoxStepsRecord.log(fileName: name) else { return nil }
            return TermSteps.decode(
                rows: Self.lastRows("\(directory)/\(name)"), agent: log.agent.rawValue, seat: log.seat, project: project
            ).last
        }
    }

    /// The whole lines in the log's last `tail` bytes; never through a link.
    static func lastRows(_ path: String) -> [String] {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            let handle = FileHandle(forReadingAtPath: path)
        else { return [] }
        defer { try? handle.close() }
        let start = max(0, Int(info.st_size) - tail)
        do {
            try handle.seek(toOffset: UInt64(start))
            guard let data = try handle.read(upToCount: tail) else { return [] }
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            return (start > 0 ? lines.dropFirst() : lines[...]).filter { $0.hasPrefix("{") }.map(String.init)
        } catch {
            return []
        }
    }
}
