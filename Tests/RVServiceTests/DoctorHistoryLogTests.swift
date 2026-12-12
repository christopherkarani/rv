#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVService

/// `doctor-history.jsonl`: owner-only, one link, no symlink, a week kept,
/// 64 KiB at most, and never a command, key or path in it.
struct DoctorHistoryLogTests {
    static let now: Int64 = 1_800_000_000

    static func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func event(_ at: Int64 = now, kind: DoctorHistoryKind = .healed, words: String = "Restarted rvd") -> DoctorHistoryEvent {
        DoctorHistoryEvent(at: at, kind: kind, check: "rvd-down", words: words)
    }

    @Test func appendThenReadRoundTrips() throws {
        let dir = try Self.tempDirectory()
        let events = [Self.event(kind: .broke, words: "rvd stopped answering"), Self.event()]
        #expect(DoctorHistoryLog.append(events, configDirectory: dir, now: Self.now))
        let url = DoctorHistoryLog.url(configDirectory: dir)
        #expect(DoctorHistoryLog.read(url: url, now: Self.now) == events)
        var info = stat()
        #expect(stat(url.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasPrefix(#"{"at":1800000000,"check":"rvd-down","kind":"broke""#))
    }

    @Test func eventsOlderThanAWeekAreDroppedOnRead() throws {
        let dir = try Self.tempDirectory()
        let old = Self.event(Self.now - DoctorHistoryLog.keepSeconds - 1)
        #expect(DoctorHistoryLog.append([old, Self.event()], configDirectory: dir, now: Self.now))
        #expect(DoctorHistoryLog.read(url: DoctorHistoryLog.url(configDirectory: dir), now: Self.now) == [Self.event()])
    }

    @Test func theFileStaysUnderItsCap() throws {
        let dir = try Self.tempDirectory()
        let words = String(repeating: "x", count: 150)
        for index in 0..<800 {
            DoctorHistoryLog.append([Self.event(Self.now - 1000 + Int64(index), words: words)], configDirectory: dir, now: Self.now)
        }
        let size = try FileManager.default.attributesOfItem(atPath: DoctorHistoryLog.url(configDirectory: dir).path)[.size] as? Int
        #expect((size ?? .max) <= DoctorHistoryLog.maxBytes)
        let read = DoctorHistoryLog.read(url: DoctorHistoryLog.url(configDirectory: dir), now: Self.now)
        #expect(read.last?.at == Self.now - 1000 + 799, "the newest is kept, the oldest dropped")
    }

    @Test func unsafeWordsNeverLand() throws {
        let dir = try Self.tempDirectory()
        for words in ["rm -rf ~", "/Users/c/.claude/settings.json", "a\nb", "$(id)", "", String(repeating: "x", count: 161)] {
            #expect(DoctorHistoryLog.append([Self.event(words: words)], configDirectory: dir, now: Self.now) == false)
        }
        var bad = Self.event()
        bad.check = "Hook Lost"
        #expect(DoctorHistoryLog.append([bad], configDirectory: dir, now: Self.now) == false)
        bad = Self.event()
        bad.cost = "/etc/passwd"
        #expect(DoctorHistoryLog.line(bad) == nil)
        #expect(FileManager.default.fileExists(atPath: DoctorHistoryLog.url(configDirectory: dir).path) == false)
    }

    @Test func aLineWithAPathInItIsSkippedOnRead() {
        let text = #"{"at":1800000000,"check":"rvd-down","kind":"healed","words":"see /Users/c"}"# + "\n"
            + #"{"at":1800000000,"check":"rvd-down","kind":"healed","words":"Restarted rvd"}"# + "\n"
        #expect(DoctorHistoryLog.parse(text, now: Self.now) == [Self.event()])
    }

    @Test func aSymlinkIsNeverFollowed() throws {
        let dir = try Self.tempDirectory()
        let target = dir.appendingPathComponent("elsewhere")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(
            atPath: DoctorHistoryLog.url(configDirectory: dir).path, withDestinationPath: target.path)
        #expect(DoctorHistoryLog.append([Self.event()], configDirectory: dir, now: Self.now) == false)
        #expect(try Data(contentsOf: target).isEmpty)
        #expect(DoctorHistoryLog.read(url: DoctorHistoryLog.url(configDirectory: dir), now: Self.now).isEmpty)
    }

    @Test func aHardLinkOrAWiderModeIsRefused() throws {
        let dir = try Self.tempDirectory()
        let url = DoctorHistoryLog.url(configDirectory: dir)
        #expect(DoctorHistoryLog.append([Self.event()], configDirectory: dir, now: Self.now))
        #expect(link(url.path, dir.appendingPathComponent("other").path) == 0)
        #expect(DoctorHistoryLog.append([Self.event()], configDirectory: dir, now: Self.now) == false)
        unlink(dir.appendingPathComponent("other").path)
        #expect(chmod(url.path, 0o644) == 0)
        #expect(DoctorHistoryLog.append([Self.event()], configDirectory: dir, now: Self.now) == false)
    }

    @Test func noConfigDirectoryIsNeverCreated() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rv-none-\(UUID().uuidString)")
        #expect(DoctorHistoryLog.append([Self.event()], configDirectory: dir, now: Self.now) == false)
        #expect(DoctorHistoryLog.markSeen(configDirectory: dir, now: Self.now) == false)
        #expect(FileManager.default.fileExists(atPath: dir.path) == false)
    }

    @Test func theLastSeenStampRoundTrips() throws {
        let dir = try Self.tempDirectory()
        #expect(DoctorHistoryLog.lastSeen(configDirectory: dir) == nil)
        #expect(DoctorHistoryLog.markSeen(configDirectory: dir, now: Self.now))
        #expect(DoctorHistoryLog.lastSeen(configDirectory: dir) == Self.now)
        var info = stat()
        #expect(stat(dir.appendingPathComponent(DoctorHistoryLog.seenFileName).path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
    }
}
