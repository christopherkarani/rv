import Foundation
import RVDomain
import RVPolicy
import RVUndo
import Testing
@testable import RVService
import RVHistory

/// Under the lean stop list a shell write outside the project runs; when
/// it replaces a file there, rv keeps the old one first (`rv undo`).
@Suite("Lean: a copy before an outside overwrite", .copyBudget(.seconds(30)), .timeLimit(.minutes(4)))
struct LeanOutsideCopyTests {
    static func outsideFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return URL(fileURLWithPath: try #require(UndoKeeper.realPath(folder.path)), isDirectory: true)
    }

    static func apply(_ command: String, _ place: LeanStopsTests.Place) async -> EvaluationResult {
        await GatedEvaluate().apply(
            command: ShellCommand(rawValue: command), cwd: place.cwd, home: place.lean,
            grants: EphemeralAllowOnceTable(), now: LeanStopsTests.now, allowlist: { .empty }, host: .hook(.codex))
    }

    static func store(_ place: LeanStopsTests.Place) -> UndoStore {
        UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: place.lean))
    }

    @Test("an overwrite outside the repository runs, with the old file kept; undo puts it back beside the new one")
    func overwriteKeepsCopy() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let folder = try Self.outsideFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = folder.appendingPathComponent("report.txt")
        try "old report".write(to: report, atomically: true, encoding: .utf8)
        let result = await Self.apply("cp notes.txt \(report.path)", place)
        #expect(result.decision == .allow)
        let kept = try #require(Self.store(place).list().first)
        #expect(kept.kind == .outside)
        #expect(kept.reason == .watched)
        #expect(kept.paths == [report.path])
        // The command runs; then `rv undo` puts the old one back.
        try "notes".write(to: report, atomically: true, encoding: .utf8)
        let outcome = try UndoRestore.restore(kept, from: Self.store(place), into: "")
        #expect(outcome == .putBack([UndoPutBack(path: report.path, beside: "report.txt.from-agent")]))
        #expect(try String(contentsOf: report, encoding: .utf8) == "old report")
        #expect(try String(contentsOf: folder.appendingPathComponent("report.txt.from-agent"), encoding: .utf8) == "notes")
    }

    @Test("a program rv can't read keeps what its text names outside the project too", arguments: [
        "awk 'BEGIN{printf \"\" > \"REPORT\"}'", "python3 - <<'E' > REPORT\nprint(d['a'])\nE",
    ])
    func unreadOverwriteKeepsCopy(_ form: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let folder = try Self.outsideFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = folder.appendingPathComponent("report.txt")
        try "old report".write(to: report, atomically: true, encoding: .utf8)
        #expect(await Self.apply(form.replacingOccurrences(of: "REPORT", with: report.path), place).decision == .allow)
        let kept = Self.store(place).list()
        #expect(kept.contains { $0.kind == .outside && $0.paths == [report.path] }, "\(kept.map(\.kind))")
    }

    @Test("a brand-new file outside runs and keeps no copy")
    func newFileKeepsNone() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let folder = try Self.outsideFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = await Self.apply("cp notes.txt \(folder.appendingPathComponent("new.txt").path)", place)
        #expect(result.decision == .allow)
        #expect(Self.store(place).list().isEmpty)
    }

    @Test("over the size limit: the write still runs, with a one-line note and no copy")
    func overLimitStillRuns() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let folder = try Self.outsideFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let big = folder.appendingPathComponent("big.bin")
        #expect(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UndoLimits.maxBytes + 1)
        try handle.close()
        let result = await Self.apply("echo hi > \(big.path)", place)
        #expect(result.decision == .allow)
        let kept = try #require(Self.store(place).list().first)
        #expect(kept.kind == .skipped)
        #expect(kept.notes == [UndoSkip.tooBig(bytes: UndoLimits.maxBytes + 1).note])
    }

    @Test("a protected path outside still stops, and nothing is copied")
    func protectedStillStops() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let ssh = URL(fileURLWithPath: place.lean.rawValue).appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try "Host *".write(to: ssh.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        for command in ["cp notes.txt ~/.ssh/config", "cp notes.txt \(ssh.path)/config", "echo x > ~/.ssh/config"] {
            let result = await Self.apply(command, place)
            if case .allow = result.decision { Issue.record("\(command) must still stop") }
        }
        #expect(Self.store(place).list().isEmpty)
    }

    @Test("the ask-tier way back never plans an outside write")
    func askTierUnchanged() throws {
        let target = FilesystemTarget(
            apparent: "/tmp/x/report.txt", canonical: "/tmp/x/report.txt", scope: .outsideRepository, kind: .unknown)
        #expect(UndoPlan.target(for: .filesystem(.overwrite(targets: [target])), cwd: "/r") == nil)
    }
}
