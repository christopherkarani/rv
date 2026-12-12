#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVService

/// Hook miss notes: one line per stop rvd caused (time, agent, reason,
/// wait), never the command; a week kept and the file capped.
struct HookMissNotesTests {
    static let now: Int64 = 1_800_000_000

    static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-miss-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func theLineMatchesTheCHookByteForByte() {
        // `rv_hook_miss_line` (rvd_state_test.c pins the same bytes).
        #expect(HookMissNotes.line(HookMissNote(at: Self.now, agent: "claude", reason: "rv.hook/timeout", waitedMs: 8012))
            == "{\"at\":1800000000,\"agent\":\"claude\",\"reason\":\"rv.hook/timeout\",\"waited_ms\":8012}\n")
        #expect(HookMissNotes.line(HookMissNote(at: Self.now, agent: "codex", reason: "rv.hook/unreachable"))
            == "{\"at\":1800000000,\"agent\":\"codex\",\"reason\":\"rv.hook/unreachable\"}\n")
    }

    @Test func onlyClosedVocabularyFieldsAreWritten() {
        for agent in ["claude\"", "Claude", "", "rm -rf ~", String(repeating: "a", count: 49)] {
            #expect(HookMissNotes.line(HookMissNote(at: Self.now, agent: agent, reason: "rv.hook/timeout")) == nil, "\(agent)")
        }
        #expect(HookMissNotes.line(HookMissNote(at: Self.now, agent: "claude", reason: "git push --force")) == nil)
    }

    @Test func aWeekIsKeptAndTheOldestGoFirst() {
        let rows = [
            HookMissNote(at: Self.now - 8 * 86_400, agent: "claude", reason: "rv.hook/timeout"),
            HookMissNote(at: Self.now - 6 * 86_400, agent: "codex", reason: "rv.hook/timeout"),
            HookMissNote(at: Self.now + 3_600, agent: "cursor", reason: "rv.hook/untrusted"),
            HookMissNote(at: Self.now - 10, agent: "claude", reason: "rv.hook/unreachable"),
        ].compactMap(HookMissNotes.line).joined() + "junk\n{\"at\":1800000000,\"agent\":\"clau"
        let kept = HookMissNotes.retain(rows, now: Self.now, budget: .max)
        #expect(kept.contains("codex"))
        #expect(kept.contains("rv.hook/unreachable"))
        #expect(kept.contains("cursor") == false)
        #expect(kept.contains("junk") == false)
        #expect(kept.split(separator: "\n").count == 2)
        let tight = HookMissNotes.retain(rows, now: Self.now, budget: 70)
        #expect(tight.split(separator: "\n").count == 1)
        #expect(tight.contains("rv.hook/unreachable"))
        let notes = HookMissNotes.parse(rows, now: Self.now)
        #expect(notes.map(\.agent) == ["codex", "claude"])
        #expect(notes.map(\.kind) == [.slow, .down])
    }

    @Test func appendWritesAnOwnerOnlyFileAndReadsItBack() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let note = HookMissNote(at: Self.now, agent: "claude", reason: "rv.hook/timeout", waitedMs: 8_001)
        #expect(HookMissNotes.append(note, configDirectory: dir, now: Self.now))
        #expect(HookMissNotes.append(note, configDirectory: dir, now: Self.now))
        let url = HookMissNotes.url(configDirectory: dir)
        var info = stat()
        #expect(stat(url.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(HookMissNotes.read(url: url, now: Self.now) == [note, note])
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("8001"))
    }

    @Test func aMissingConfigDirectoryIsNeverCreated() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rv-miss-absent-\(UUID().uuidString)")
        #expect(HookMissNotes.append(
            HookMissNote(at: Self.now, agent: "claude", reason: "rv.hook/timeout"), configDirectory: dir, now: Self.now) == false)
        #expect(FileManager.default.fileExists(atPath: dir.path) == false)
    }

    @Test func theFileNeverPassesItsCap() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 0..<1_500 {
            let at = index < 700 ? Self.now - 8 * 86_400 : Self.now
            HookMissNotes.append(
                HookMissNote(at: at, agent: "codex", reason: "rv.hook/unreachable", waitedMs: Int64(index)),
                configDirectory: dir, now: Self.now)
        }
        let url = HookMissNotes.url(configDirectory: dir)
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        #expect(size > 0 && size <= HookMissNotes.maxBytes)
        let notes = HookMissNotes.read(url: url, now: Self.now)
        #expect(notes.allSatisfy { $0.at == Self.now })
        #expect(notes.last?.waitedMs == 1_499)
    }

    @Test func aSymlinkIsRefusedOnBothEnds() throws {
        let dir = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("elsewhere")
        try Data("{\"at\":1800000000,\"agent\":\"x\",\"reason\":\"y\"}\n".utf8).write(to: target)
        let url = HookMissNotes.url(configDirectory: dir)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        #expect(HookMissNotes.append(
            HookMissNote(at: Self.now, agent: "claude", reason: "rv.hook/timeout"), configDirectory: dir, now: Self.now) == false)
        #expect(HookMissNotes.read(url: url, now: Self.now).isEmpty)
    }

    @Test func theCapsMatchTheCHeader() throws {
        let header = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/rv-c/rvd_state.h"),
            encoding: .utf8)
        #expect(header.contains("#define RV_HOOK_MISS_MAX_BYTES (64 * 1024)"))
        #expect(header.contains("#define RV_HOOK_MISS_KEEP_S (7 * 24 * 60 * 60)"))
        #expect(HookMissNotes.maxBytes == 64 * 1024)
        #expect(HookMissNotes.keepSeconds == 7 * 24 * 60 * 60)
    }
}
