import Foundation
import Testing
@testable import RVIsolation

// The exact lines both journals wrote before they shared `RecordJournal`.
// Older files on disk hold these bytes, so they have to keep reading back.

private let journalID = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
private let journalDate = Date(timeIntervalSince1970: 1_766_400_000.25)

private func withJournalFile(_ body: (URL) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-journal-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try body(folder.appendingPathComponent("journal.jsonl"))
}

@Test func lifecycleJournalWritesItsRecordedLines() throws {
    let created = WorkspaceLifecycleRecord(
        kind: .created, workspace: journalID, originalPath: "/p", protectedPath: "/v",
        volumeDevice: 7, disk: "disk4", runtime: nil, recordedAt: journalDate,
        identity: WorkspaceDurableIdentity(
            savedPath: "/s", savedDevice: 1, savedInode: 2, quarantinePath: "/q", volumeDevice: 7, disk: "disk4",
            mountSource: "/dev/disk4", imagePath: nil, imageDevice: nil, imageInode: nil, lockPath: "/l",
            lockDevice: 3, lockInode: 4, ownerToken: journalID, snapshotPath: "/n", snapshotDevice: 5,
            snapshotInode: 6))
    let ended = WorkspaceLifecycleRecord(
        kind: .runtimeEnded, workspace: journalID, originalPath: "/p", protectedPath: "/v",
        volumeDevice: nil, disk: nil, runtime: journalID, recordedAt: journalDate, processGroup: 9,
        processStartSeconds: 10, processStartMicroseconds: 11, blockReason: "b", host: journalID, endReason: "timeout")
    try withJournalFile { file in
        try WorkspaceLifecycleLog.append(created, to: file).get()
        try WorkspaceLifecycleLog.append(ended, to: file).get()
        #expect(try String(contentsOf: file, encoding: .utf8) == #"""
            {"disk":"disk4","identity":{"disk":"disk4","lockDevice":3,"lockInode":4,"lockPath":"\/l","mountSource":"\/dev\/disk4","ownerToken":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","quarantinePath":"\/q","savedDevice":1,"savedInode":2,"savedPath":"\/s","snapshotDevice":5,"snapshotInode":6,"snapshotPath":"\/n","volumeDevice":7},"kind":"created","originalPath":"\/p","protectedPath":"\/v","recordedAt":1766400000.25,"volumeDevice":7,"workspace":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"}
            {"blockReason":"b","endReason":"timeout","host":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","kind":"runtimeEnded","originalPath":"\/p","processGroup":9,"processStartMicroseconds":11,"processStartSeconds":10,"protectedPath":"\/v","recordedAt":1766400000.25,"runtime":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","workspace":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"}

            """#)
        #expect(WorkspaceLifecycleLog.records(at: file) == [created, ended])
    }
}

@Test func agentJournalWritesItsRecordedLine() throws {
    let record = AgentInstanceJournalRecord(
        kind: .finished, instance: journalID, workspace: journalID, runtime: journalID, definition: "codex",
        revision: "r1", ownerUID: 501, assurance: "a", recordedAt: journalDate, detail: "revoked:exit")
    try withJournalFile { file in
        try AgentInstanceJournal.append(record, to: file).get()
        #expect(try String(contentsOf: file, encoding: .utf8) == #"""
            {"assurance":"a","definition":"codex","detail":"revoked:exit","instance":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","kind":"finished","ownerUID":501,"recordedAt":1766400000.25,"revision":"r1","runtime":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","workspace":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"}

            """#)
        #expect(AgentInstanceJournal.records(at: file) == [record])
    }
}

/// A damaged file says how it is damaged; it never reads as a clean history.
@Test(arguments: [
    ("", 0, false, false), ("\n", 0, false, false), ("GOOD\n", 1, false, false), ("GOOD", 1, false, false),
    ("GOOD\nGOO", 1, true, false), ("GOOD\n{}\n", 1, true, false), ("{}\nGOOD\n", 1, false, true),
    ("{}\n\nGOO", 0, true, true), ("GOOD\n\nGOOD\n", 2, false, false), ("KIND\nGOOD\n", 1, false, true),
])
func damagedJournalSaysHow(text: String, records: Int, torn: Bool, corrupt: Bool) throws {
    let good = #"{"assurance":"a","definition":"codex","instance":"\#(journalID)","kind":"finished","ownerUID":501,"recordedAt":1,"revision":"r1","runtime":"\#(journalID)","workspace":"\#(journalID)"}"#
    let body = text.replacingOccurrences(of: "GOOD", with: good)
        .replacingOccurrences(of: "GOO", with: String(good.dropLast(9)))
        .replacingOccurrences(of: "KIND", with: good.replacingOccurrences(of: "finished", with: "future"))
    try withJournalFile { file in
        try Data(body.utf8).write(to: file)
        guard case .decoded(let read) = AgentInstanceJournal.load(at: file) else {
            Issue.record("\(text) did not decode")
            return
        }
        #expect(read.records.count == records)
        #expect(read.tornTrailing == torn)
        #expect(read.interiorCorruption == corrupt)
    }
}

@Test func journalThatCannotBeReadIsNotEmpty() throws {
    try withJournalFile { file in
        #expect(AgentInstanceJournal.load(at: file) == .missing)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(AgentInstanceJournal.load(at: file) == .unreadable)
    }
}
