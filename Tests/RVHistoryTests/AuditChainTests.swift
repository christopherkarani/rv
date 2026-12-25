#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVHistory

@Suite("AuditChain")
struct AuditChainTests {
    private func event(_ subject: String) -> AuditEvent {
        AuditEvent(
            time: Date(timeIntervalSince1970: 1_791_900_000), kind: .mcpCall, decision: .allowed, subject: subject,
            source: AuditLedger.Source.audit.rawValue)
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-chain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func lines(_ dir: URL) throws -> [String] {
        try String(contentsOf: AuditLog.fileURL(configDirectory: dir), encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    private func hash(_ line: String) -> String { RVDigest.sha256Hex(Array(line.utf8)) }

    @Test func eachLineCarriesTheHashOfThePreviousLine() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["a", "b", "c"] { #expect(AuditLog.append(event(name), configDirectory: dir)) }
        let written = try lines(dir)
        let prevs = try written.map { try #require(AuditLedger.event(fromLine: Substring($0), source: .audit)?.prev) }
        #expect(prevs == [AuditChain.genesis, hash(written[0]), hash(written[1])])

        let report = try AuditChain.verify(fileURL: AuditLog.fileURL(configDirectory: dir)).get()
        #expect(report == AuditChainReport(lines: 3, unchained: 0, head: hash(written[2]), firstBreak: nil))
        #expect(AuditChain.head(fileURL: AuditLog.fileURL(configDirectory: dir)) == hash(written[2]))
    }

    @Test func theChainStartsAfterLinesWrittenBeforeIt() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = #"{"decision":"info","detail":{},"kind":"admission","schema":"rv.audit.v1","source":"audit.jsonl","subject":"old","time":"2026-01-01T00:00:00Z"}"#
        try Data((legacy + "\n").utf8).write(to: AuditLog.fileURL(configDirectory: dir))
        #expect(AuditLog.append(event("new"), configDirectory: dir))
        let written = try lines(dir)
        #expect(AuditLedger.event(fromLine: Substring(written[1]), source: .audit)?.prev == hash(legacy))
        let report = try AuditChain.verify(fileURL: AuditLog.fileURL(configDirectory: dir)).get()
        #expect(report == AuditChainReport(lines: 2, unchained: 1, head: hash(written[1]), firstBreak: nil))
    }

    @Test func aTornLastLineIsIsolatedAndReported() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AuditLog.append(event("a"), configDirectory: dir))
        let handle = try FileHandle(forWritingTo: AuditLog.fileURL(configDirectory: dir))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"torn":"#.utf8))
        try handle.close()
        #expect(AuditLog.append(event("b"), configDirectory: dir))
        let written = try lines(dir)
        #expect(written.count == 3)
        #expect(written[1] == #"{"torn":"#)
        #expect(AuditLedger.event(fromLine: Substring(written[2]), source: .audit)?.prev == hash(written[1]))
        let report = try AuditChain.verify(fileURL: AuditLog.fileURL(configDirectory: dir)).get()
        #expect(report.firstBreak == nil)
        #expect(report.cutShort == [2])
        // The bytes left of it are chained like any line's.
        let changed = written[0] + "\n" + #"{"turn":"# + "\n" + written[2] + "\n"
        #expect(AuditChain.verify(Data(changed.utf8)).firstBreak
            == AuditChainReport.Break(line: 3, reason: "prev does not match line 2"))
    }

    @Test("a last line cut short is a lost record, wherever the cut fell")
    func lastLineCutAnywhere() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AuditLog.append(event("a"), configDirectory: dir))
        #expect(AuditLog.append(event(#"b "quoted" \\ {x} [y] é"#), configDirectory: dir))
        let written = try lines(dir)
        let (first, second) = (Data((written[0] + "\n").utf8), Data(written[1].utf8))
        for length in 1..<second.count {
            let report = AuditChain.verify(first + second.prefix(length))
            #expect(report.firstBreak == nil, "cut after \(length) bytes")
            #expect(report.cutShort == [2], "cut after \(length) bytes")
        }
        #expect(AuditChain.verify(first + second).cutShort == [])
        // The only line there is.
        #expect(AuditChain.verify(second.prefix(9)).isIntact)
    }

    @Test("text that is no row's start is a break", arguments: ["garbage", "[1", #"{"a":1}}"#, "{a", " {\"a\":1", "0"])
    func notARow(_ line: String) throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AuditLog.append(event("a"), configDirectory: dir))
        let report = AuditChain.verify(Data((try lines(dir)[0] + "\n" + line).utf8))
        #expect(report.firstBreak == AuditChainReport.Break(line: 2, reason: "not a JSON object"))
        #expect(report.cutShort == [])
    }

    @Test("a write the disk cuts short is taken back", arguments: [0, 1, 40])
    func fullDisk(_ room: Int) throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AuditLog.append(event("a"), configDirectory: dir))
        let url = AuditLog.fileURL(configDirectory: dir)
        let before = try Data(contentsOf: url)
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var left = room
        let written = AuditLog.writeWhole(handle.fileDescriptor, Data(repeating: UInt8(ascii: "x"), count: 100)) { fd, bytes in
            let part = Array(bytes.prefix(left))
            left -= part.count
            guard part.isEmpty == false else { errno = ENOSPC; return -1 }
            return write(fd, part, part.count)
        }
        #expect(written == false)
        #expect(try Data(contentsOf: url) == before)
        #expect(AuditLog.append(event("b"), configDirectory: dir))
        #expect(try AuditChain.verify(fileURL: url).get().isIntact)
    }

    @Test(arguments: [
        ("edit", 2, "prev does not match line 1"),
        ("delete", 2, "prev does not match line 1"),
        ("insert", 2, "no prev after the chain started"),
        ("reorder", 1, "prev is not the start of the chain"),
    ])
    func tamperingIsFound(_ change: String, _ line: Int, _ reason: String) throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["a", "b", "c", "d"] { #expect(AuditLog.append(event(name), configDirectory: dir)) }
        var written = try lines(dir)
        switch change {
        case "edit": written[0] = written[0].replacingOccurrences(of: #""subject":"a""#, with: #""subject":"z""#)
        case "delete": written.remove(at: 1)
        case "insert":
            written.insert(#"{"decision":"allowed","detail":{},"kind":"mcp.call","schema":"rv.audit.v1","source":"audit.jsonl","subject":"x","time":"2026-10-13T00:00:00Z"}"#, at: 1)
        default: written.swapAt(0, 1)
        }
        let data = Data((written.joined(separator: "\n") + "\n").utf8)
        let report = AuditChain.verify(data)
        #expect(report.firstBreak == AuditChainReport.Break(line: line, reason: reason))
        #expect(report.isIntact == false)
    }

    @Test func strippingPrevFromEveryLineIsNotIntact() {
        let line = #"{"decision":"allowed","detail":{},"kind":"mcp.call","schema":"rv.audit.v1","source":"audit.jsonl","subject":"a","time":"2026-10-13T00:00:00Z"}"#
        let stripped = AuditChain.verify(Data((line + "\n" + line + "\n").utf8))
        #expect(stripped.isIntact == false)
        #expect(stripped.firstBreak == AuditChainReport.Break(line: 1, reason: "no prev on any line"))
        let nulled = #"{"prev":null,"decision":"allowed","kind":"mcp.call","subject":"a"}"#
        #expect(AuditChain.verify(Data((nulled + "\n").utf8)).isIntact == false)
    }

    @Test func emptyOrMissingFileIsIntact() throws {
        #expect(AuditChain.verify(Data()) == AuditChainReport(lines: 0, unchained: 0, head: AuditChain.genesis, firstBreak: nil))
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("rv-none-\(UUID().uuidString).jsonl")
        #expect(try AuditChain.verify(fileURL: missing).get().lines == 0)
        #expect(AuditChain.head(fileURL: missing) == nil)
    }

    @Test func duplicateNonStringAndOversizedLinesBreakTheChain() {
        let genesis = AuditChain.genesis
        let duplicate = "{\"prev\":\"" + genesis + "\",\"prev\":\"" + genesis + "\",\"decision\":\"allowed\",\"kind\":\"mcp.call\",\"subject\":\"a\"}"
        #expect(AuditChain.verify(Data((duplicate + "\n").utf8)).firstBreak
            == AuditChainReport.Break(line: 1, reason: "duplicate key"))
        let escapedDuplicate = "{\"prev\":\"" + genesis + "\",\"\\u0070rev\":\"" + genesis + "\",\"decision\":\"allowed\",\"kind\":\"mcp.call\",\"subject\":\"a\"}"
        #expect(AuditChain.verify(Data((escapedDuplicate + "\n").utf8)).firstBreak?.reason == "duplicate key")
        let numericPrev = #"{"prev":7,"decision":"allowed","kind":"mcp.call","subject":"a"}"#
        #expect(AuditChain.verify(Data((numericPrev + "\n").utf8)).firstBreak?.reason == "prev is not a string")
        let oversized = String(repeating: "x", count: AuditChain.maximumLineBytes + 1)
        #expect(AuditChain.verify(Data((oversized + "\n").utf8)).firstBreak?.reason.contains("larger") == true)
    }

    @Test func verifyRefusesSymlinks() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AuditLog.append(event("a"), configDirectory: dir))
        let link = dir.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: AuditLog.fileURL(configDirectory: dir))
        if case .success = AuditChain.verify(fileURL: link) {
            Issue.record("verifying through a symlink must fail")
        }
    }

    /// `rv audit verify` used to wait on it for good.
    @Test(.timeLimit(.minutes(1))) func aPipeIsRefusedNotWaitedOn() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(mkfifo(AuditLog.fileURL(configDirectory: dir).path, 0o600) == 0)
        if case .success = AuditChain.verify(fileURL: AuditLog.fileURL(configDirectory: dir)) {
            Issue.record("verifying a pipe must fail")
        }
        #expect(AuditLedger(configDirectory: dir).events(after: AuditCursor(), limit: 10).events.isEmpty)
    }

    @Test func forwardedEventsCarryTheirLinkAndHead() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AuditLog.append(event("a"), configDirectory: dir))
        #expect(AuditLog.append(event("b"), configDirectory: dir))
        let written = try lines(dir)
        let (events, _) = AuditLedger(configDirectory: dir).events(after: AuditCursor(), limit: 10)
        #expect(events.map(\.chainHead) == [hash(written[0]), hash(written[1])])
        let unmapped = try #require(AuditOCSF.object(events[1], hostName: "h")["unmapped"] as? [String: Any])
        #expect(unmapped["rv_prev"] as? String == hash(written[0]))
        #expect(unmapped["rv_chain_head"] as? String == hash(written[1]))
    }
}

extension AuditChainTests {
    @Test func surrogateEscapedDuplicateKeysBreakTheChain() {
        let line = "{\"\\ud83d\\ude00\":1,\"prev\":\"" + AuditChain.genesis + "\",\"prev\":\"" + AuditChain.genesis + "\",\"decision\":\"allowed\",\"kind\":\"mcp.call\",\"subject\":\"a\"}"
        #expect(AuditChain.verify(Data((line + "\n").utf8)).firstBreak?.reason == "duplicate key")
    }
}

@Suite("AuditOCSF secret misuse")
struct AuditOCSFMisuseTests {
    @Test func misuseIsAHighSeverityDetectionFindingAlert() throws {
        let event = AuditEvent(
            time: Date(timeIntervalSince1970: 0), kind: .secretMisuse, decision: .denied, subject: "OPENAI_API_KEY",
            reason: "placeholder is not allowed in this part of the request for this secret", source: "secret-gateway",
            detail: ["refusal": "surfaceNotAllowed", "method": "GET", "path": "/s/OPENAI_API_KEY/models"])
        let object = AuditOCSF.object(event, hostName: "h")
        #expect(object["class_uid"] as? Int == 2004)
        #expect(object["severity_id"] as? Int == 4)
        #expect(object["severity"] as? String == "High")
        #expect(object["is_alert"] as? Bool == true)
        let finding = try #require(object["finding_info"] as? [String: Any])
        #expect(finding["uid"] as? String == "rv.secret.misuse")
        #expect(AuditEventKind.secretMisuse.matches("secret"))
        let use = AuditOCSF.object(
            AuditEvent(time: Date(), kind: .secretUse, decision: .denied, subject: "X", source: "secret-gateway"),
            hostName: "h")
        #expect(use["class_uid"] as? Int == 6003)
        #expect(use["is_alert"] == nil)
    }
}
