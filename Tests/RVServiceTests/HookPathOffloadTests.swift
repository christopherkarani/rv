import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVPolicy
import Synchronization
import Testing
@testable import RVService

/// The file door runs off the cooperative pool (`runFileOffloaded`), and
/// the rows rvd writes after a decision wait a bounded time for a lock
/// another process holds (`GatedEffectLocks`).
///
/// The limit only catches a hang: on a 3-core Mac the async tests here wait
/// two minutes for a pool thread while the suites beside them keep it busy.
@Suite(.timeLimit(.minutes(5)))
struct HookPathOffloadTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private final class Lines: Sendable {
        let written = Mutex<[String]>([])
        var count: Int { written.withLock { $0.count } }
    }

    @Test(arguments: ["/nonexistent/rv-offload/notes.txt", "/nonexistent/rv-offload/.env"])
    func theOffloadedFileDoorDecidesAsTheInlineOne(_ path: String) async {
        let world = LiveEvaluateWorld(home: nil)
        let action = FileToolAction(kind: .write, path: FileToolPath(rawValue: path))
        let inline = world.runFile(action: action, cwd: nil, host: .hook(.claude))
        let offloaded = await world.runFileOffloaded(action: action, cwd: nil, host: .hook(.claude))
        #expect(offloaded.decision == inline.decision)
        #expect((offloaded.decision == .allow) == path.hasSuffix("notes.txt"))
    }

    /// The hook deadline is task-local: the offload rebinds it on the
    /// queue thread, so a late file check still trips it (and `HookDoor`
    /// answers the timeout deny) instead of reading as having no budget.
    @Test func aLateOffloadedFileCheckStillTripsTheHookDeadline() async {
        let world = LiveEvaluateWorld(home: nil)
        let action = FileToolAction(kind: .write, path: FileToolPath(rawValue: "/nonexistent/rv-offload/.env"))
        let stale = HookDeadline(receivedAt: .now - .seconds(30))
        let result = await HookDeadline.$current.withValue(stale) {
            await world.runFileOffloaded(action: action, cwd: nil, host: .hook(.claude))
        }
        #expect(result.decision != .allow)
        #expect(stale.hasTripped)
    }

    @Test func aHeldDenialLedgerLockDropsTheRowWithinItsWaitAndSaysSo() throws {
        let homeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-ledger-lock-\(UUID().uuidString)", isDirectory: true)
        let config = homeURL.appendingPathComponent(".config/rv", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: homeURL) }
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let ledger = DenialLedger(configDirectory: config)
        let row = GatedEffect.DenialRow(
            at: Self.now, host: .hook(.claude), tool: .bash,
            ruleID: RuleID(pack: PackID(unchecked: "core.git"), pattern: "reset-hard"),
            category: .pack(PackID(unchecked: "core.git")), path: "")
        let lines = Lines()
        let dropLog = AuditDropLog(write: { line in lines.written.withLock { $0.append(line) } })
        // Another process's hold: a second open of the lock file.
        let lockURL = DenialLedgerPaths(configDirectory: config).lockURL
        let started = ContinuousClock.now
        try ExclusiveFileLock.withLock(at: lockURL) {
            GatedEvaluate.recordLedgerRow(
                row, home: home, wait: AuditLog.LockWait(timeout: .milliseconds(100)), dropLog: dropLog)
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(lines.count == 1)
        #expect(lines.written.withLock { $0.first?.contains("dropped a denial-ledger row") } == true)
        #expect(lines.written.withLock { $0.first?.contains("rv audit verify") } == false)
        #expect(ledger.records(asOf: Self.now).isEmpty)
        // Once the lock is free the row lands, and nothing more is reported.
        GatedEvaluate.recordLedgerRow(row, home: home, dropLog: dropLog)
        #expect(ledger.records(asOf: Self.now).count == 1)
        #expect(lines.count == 1)
    }

    @Test func aHeldExemptionLogLockDropsTheRowWithinItsWaitAndSaysSo() throws {
        let homeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-exempt-lock-\(UUID().uuidString)", isDirectory: true)
        let config = homeURL.appendingPathComponent(".config/rv", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: homeURL) }
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let lines = Lines()
        let dropLog = AuditDropLog(write: { line in lines.written.withLock { $0.append(line) } })
        let audit = GatedEffect.ExemptionAudit(dropped: ["*.pem"], workspace: nil, at: Self.now)
        let lockURL = GatedEvaluate.exemptionDropsFileURL(home: home).appendingPathExtension("lock")
        try ExclusiveFileLock.withLock(at: lockURL) {
            GatedEvaluate.recordExemptionAudit(
                audit, home: home, wait: AuditLog.LockWait(timeout: .milliseconds(50)), dropLog: dropLog)
        }
        #expect(lines.written.withLock { $0.first?.contains("dropped a repo-exemption row") } == true)
        GatedEvaluate.recordExemptionAudit(audit, home: home, dropLog: dropLog)
        #expect(lines.count == 1)
        #expect(FileManager.default.fileExists(atPath: GatedEvaluate.exemptionDropsFileURL(home: home).path))
    }
}
