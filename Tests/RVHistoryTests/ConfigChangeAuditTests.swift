#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@_spi(OwnerCheck) @testable import RVHistory

@Suite("Config change audit")
struct ConfigChangeAuditTests {
    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-config-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func events(_ directory: URL) -> [AuditEvent] {
        AuditLedger(configDirectory: directory).events(AuditFilter(kinds: ["config", "policy"]))
    }

    /// audit.jsonl as a directory: every append fails.
    private func breakLog(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: AuditLog.fileURL(configDirectory: directory), withIntermediateDirectories: true)
    }

    private func setting(_ direction: ConfigChangeAudit.Direction) -> AuditEvent {
        ConfigChangeAudit.setting("safety.level", from: "normal", to: "strict", direction: direction)
    }

    private var owner: ChangeAuthority { .owner(OwnerApproval(checked: "owner (test)")) }

    @Test func settingCarriesPriorNewAndDirection() {
        let event = setting(.tightening)
        #expect(event.kind == .configChanged)
        #expect(event.decision == .info)
        #expect(event.subject == "safety.level")
        #expect(event.source == AuditLedger.Source.audit.rawValue)
        #expect(event.detail == [
            "setting": "safety.level", "prior": "normal", "new": "strict", "authorized_by": "none",
            "direction": "tightening",
        ])
        #expect(setting(.loosening).detail["direction"] == "loosening")
    }

    @Test func policyEventNamesRevisionsAndHashesOnly() {
        let event = ConfigChangeAudit.policy(
            layer: "repo", change: "save", revision: 4, hash: "abc", ruleCount: 2,
            prior: (revision: 3, hash: "def", ruleCount: 1), direction: .loosening, workspace: "~/w")
        #expect(event.kind == .policyChanged)
        #expect(event.subject == "repo")
        #expect(event.workspace == "~/w")
        #expect(event.detail["revision"] == "4")
        #expect(event.detail["prior_revision"] == "3")
        #expect(event.detail["hash"] == "abc")
        #expect(event.detail["prior_hash"] == "def")
        #expect(event.detail["rule_count"] == "2")
        #expect(AuditEventKind.policyChanged.matches("policy"))
        #expect(AuditEventKind.policyManaged.matches("policy"))
    }

    @Test func workspacePathsShowTheHomeAsTilde() {
        let config = URL(fileURLWithPath: "/Users/someone/.config/rv", isDirectory: true)
        #expect(ConfigChangeAudit.redacted("/Users/someone/src/app", configDirectory: config) == "~/src/app")
        #expect(ConfigChangeAudit.redacted("/srv/app", configDirectory: config) == "/srv/app")
        // A config directory that is not <home>/.config/rv names no home.
        let other = URL(fileURLWithPath: "/tmp/rv-config", isDirectory: true)
        #expect(ConfigChangeAudit.redacted("/Users/someone/src/app", configDirectory: other) == "/Users/someone/src/app")
    }

    @Test func commitRecordsBeforeWritingAndTheChainVerifies() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let seenBeforeWrite = try ConfigChangeAudit.commit(setting(.tightening), by: .notAsked, configDirectory: directory) {
            events(directory).count
        }
        #expect(seenBeforeWrite == 1)
        try ConfigChangeAudit.commit(
            ConfigChangeAudit.setting("guard.mode", from: "unset", to: "observe", direction: .loosening),
            by: owner, configDirectory: directory
        ) {}
        #expect(events(directory).map(\.subject) == ["safety.level", "guard.mode"])
        let report = try AuditChain.verify(fileURL: AuditLog.fileURL(configDirectory: directory)).get()
        #expect(report.isIntact)
        #expect(report.lines == 2)
    }

    /// The change is refused before anything is recorded or written, so a
    /// caller that never asked the owner cannot loosen the gate.
    @Test func aLooseningNobodyApprovedIsNeitherRecordedNorMade() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let refused = ConfigChangeUnrecorded(subject: "safety.level", reason: .ownerNotAsked)
        var wrote = false
        #expect(throws: refused) {
            try ConfigChangeAudit.commit(setting(.loosening), by: .notAsked, configDirectory: directory) { wrote = true }
        }
        #expect(throws: refused) {
            try ConfigChangeAudit.commit(
                setting(.loosening), by: .tightening("allowlist exception removed"), configDirectory: directory
            ) { wrote = true }
        }
        await #expect(throws: refused) {
            try await ConfigChangeAudit.commitAwaiting(
                setting(.loosening), by: .notAsked, configDirectory: directory) { wrote = true }
        }
        // No direction is not known to tighten.
        #expect(throws: ConfigChangeUnrecorded(subject: "Acme", reason: .ownerNotAsked)) {
            try ConfigChangeAudit.commit(
                ConfigChangeAudit.event(.policyManaged, subject: "Acme", detail: ["change": "x"]),
                by: .notAsked, configDirectory: directory) { wrote = true }
        }
        #expect(wrote == false)
        #expect(events(directory).isEmpty)
        #expect(refused.description == "the safety.level change needs the owner, who was not asked, so it was not made")
    }

    private var organizationChange: AuditEvent {
        ConfigChangeAudit.event(.policyManaged, subject: "Acme", detail: ["change": "serial-accepted"])
    }

    /// A loosening each unasked word is good for.
    private func covered(_ why: ChangeAuthority.Unasked) -> AuditEvent {
        func setting(_ name: String, _ detail: [String: String] = [:]) -> AuditEvent {
            ConfigChangeAudit.setting(name, from: "a", to: "b", direction: .loosening, detail: detail)
        }
        return switch why {
        case .agentRule:
            ConfigChangeAudit.policy(
                layer: "machine", change: "save", revision: 1, hash: "abc", ruleCount: 1, prior: nil,
                direction: .loosening, endsOnItsOwn: Date(timeIntervalSince1970: 1_764_252_720))
        case .autoNeverAnswered: setting("judge.mode")
        case .boxGitAccess: setting(ConfigChangeAudit.secrets, ["added": "RV_GH_GITHUB", "changed": "RV_GIT_GITHUB"])
        case .keyCommand: setting(ConfigChangeAudit.secretValue)
        }
    }

    /// A word for one kind of change is no good for another: a key command
    /// cannot turn the safety level down by naming itself.
    @Test func aWordCoversOnlyItsOwnChanges() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let refused = ConfigChangeUnrecorded(subject: "safety.level", reason: .ownerNotAsked)
        #expect(throws: refused) {
            try ConfigChangeAudit.commit(
                setting(.loosening), by: .organization(signedBy: "organization signature"),
                configDirectory: directory) {}
        }
        for why in ChangeAuthority.Unasked.allCases {
            #expect(throws: refused) {
                try ConfigChangeAudit.commit(setting(.loosening), by: .unasked(why), configDirectory: directory) {}
            }
            #expect(throws: ConfigChangeUnrecorded.self) {
                try ConfigChangeAudit.commit(organizationChange, by: .unasked(why), configDirectory: directory) {}
            }
        }
        #expect(events(directory).isEmpty)
    }

    /// `authorized_by` says who approved, or why nobody was asked.
    @Test func eachAuthorityWritesItsOwnWords() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try ConfigChangeAudit.commit(setting(.tightening), by: .notAsked, configDirectory: directory) {}
        try ConfigChangeAudit.commit(
            setting(.tightening), by: .tightening("allowlist exception removed"), configDirectory: directory) {}
        try ConfigChangeAudit.commit(setting(.loosening), by: owner, configDirectory: directory) {}
        try ConfigChangeAudit.commit(
            organizationChange, by: .organization(signedBy: "organization signature"), configDirectory: directory) {}
        for why in ChangeAuthority.Unasked.allCases {
            try ConfigChangeAudit.commit(covered(why), by: .unasked(why), configDirectory: directory) {}
        }
        let words = events(directory).map { $0.detail["authorized_by"] ?? "" }
        #expect(words.prefix(4) == [
            "none", "owner not asked (tightening: allowlist exception removed)", "owner (test)",
            "organization signature",
        ])
        #expect(words.dropFirst(4).allSatisfy { $0.hasPrefix("owner not asked (") })
        #expect(Set(words).count == words.count)
    }

    @Test func aFailedWriteIsRecordedAsPossiblyPartial() throws {
        struct WriteFailed: Error {}
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: WriteFailed.self) {
            try ConfigChangeAudit.commit(setting(.loosening), by: owner, configDirectory: directory) { throw WriteFailed() }
        }
        let recorded = events(directory)
        #expect(recorded.map(\.decision) == [.info, .failed])
        #expect(recorded.last?.reason == "write failed; may be partially applied")
    }

    @Test func anUnrecordableLooseningIsNotWritten() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try breakLog(directory)
        var wrote = false
        do {
            try ConfigChangeAudit.commit(setting(.loosening), by: owner, configDirectory: directory) { wrote = true }
            Issue.record("an unrecordable loosening was committed")
        } catch let error as ConfigChangeUnrecorded {
            #expect(error == ConfigChangeUnrecorded(subject: "safety.level"))
            #expect(error.description.hasPrefix("the audit log could not record the safety.level change"))
        }
        #expect(wrote == false)
    }

    @Test func anUnclassifiedChangeIsTreatedAsLoosening() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try breakLog(directory)
        let unclassified = ConfigChangeAudit.event(.policyManaged, subject: "Acme", detail: ["change": "x"])
        #expect(unclassified.detail["direction"] == nil)
        var wrote = false
        #expect(throws: ConfigChangeUnrecorded.self) {
            try ConfigChangeAudit.commit(unclassified, by: owner, configDirectory: directory) { wrote = true }
        }
        #expect(wrote == false)
    }

    @Test func anUnrecordableTighteningIsStillMade() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try breakLog(directory)
        var wrote = false
        try ConfigChangeAudit.commit(setting(.tightening), by: .notAsked, configDirectory: directory) { wrote = true }
        #expect(wrote)
    }

    @Test func aTighteningMadeWhileTheLogIsBusyIsStillMade() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await ConfigChangeAudit.$lockTimeout.withValue(.milliseconds(50)) {
            let holder = try holdLog(directory)
            var wrote = false
            // The late record waits on the same held lock, so it is lost too;
            // the change is made either way.
            _ = try await ConfigChangeAudit.commitAwaiting(setting(.tightening), by: .notAsked, configDirectory: directory) {
                wrote = true
            }
            release(holder)
            #expect(wrote)
        }
    }

    /// The flock is held on this thread's own descriptor: no task, no pool.
    private func holdLog(_ directory: URL) throws -> Int32 {
        guard AuditLog.append(setting(.tightening), configDirectory: directory) else { throw CancellationError() }
        let fd = open(AuditLog.fileURL(configDirectory: directory).path, O_RDWR | O_CLOEXEC)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CancellationError() }
        return fd
    }

    private func release(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    @Test func aTighteningIsRecordedLateOnceTheLogFrees() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let holder = try holdLog(directory)
        let change = setting(.tightening)
        try ConfigChangeAudit.$lockTimeout.withValue(.milliseconds(50)) {
            try ConfigChangeAudit.commit(change, by: .notAsked, configDirectory: directory) { release(holder) }
        }
        let recorded = events(directory)
        #expect(recorded.count == 2)
        #expect(recorded.last?.reason == ConfigChangeAudit.recordedLate)
        #expect(recorded.last?.detail["changed_at"] == ISO8601DateFormatter().string(from: change.time))
        #expect(try AuditChain.verify(fileURL: AuditLog.fileURL(configDirectory: directory)).get().isIntact)
    }

    @Test func aHeldLogLockRefusesALooseningWithinTheTimeout() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let holder = try holdLog(directory)
        defer { release(holder) }
        let start = ContinuousClock.now
        var wrote = false
        ConfigChangeAudit.$lockTimeout.withValue(.milliseconds(100)) {
            do {
                try ConfigChangeAudit.commit(setting(.loosening), by: owner, configDirectory: directory) { wrote = true }
                Issue.record("a loosening committed while the log was locked")
            } catch {
                #expect(error is ConfigChangeUnrecorded)
            }
        }
        #expect(wrote == false)
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(AuditLog.append(setting(.loosening), configDirectory: directory, lockTimeout: .milliseconds(20)) == false)
    }

    @Test func ocsfMapsGateChangesToDeviceConfigStateChange() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try ConfigChangeAudit.commit(
            ConfigChangeAudit.setting("guard.hosts.claude", from: "block", to: "observe", direction: .loosening),
            by: owner, configDirectory: directory
        ) {}
        let event = try #require(events(directory).first)
        let line = try #require(AuditOCSF.jsonLine(event, hostName: "h"))
        let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["class_uid"] as? Int == 5019)
        #expect(object["class_name"] as? String == "Device Config State Change")
        #expect(object["category_uid"] as? Int == 5)
        #expect(object["category_name"] as? String == "Discovery")
        #expect(object["activity_id"] as? Int == 1)
        #expect(object["activity_name"] as? String == "Log")
        #expect(object["type_uid"] as? Int == 501_901)
        // A change is neither Enabled nor Disabled as a whole.
        #expect(object["state_id"] as? Int == 99)
        #expect(object["state"] as? String == "observe")
        #expect(object["status_detail"] == nil)
        #expect(object["severity_id"] as? Int == 1)
        let device = try #require(object["device"] as? [String: Any])
        #expect(device["hostname"] as? String == "h")
        let unmapped = try #require(object["unmapped"] as? [String: Any])
        #expect(unmapped["rv_kind"] as? String == "config.changed")
        let detail = try #require(unmapped["rv_detail"] as? [String: String])
        #expect(detail["prior"] == "block")
        #expect(detail["new"] == "observe")
        #expect(detail["direction"] == "loosening")
        #expect(detail["authorized_by"] == "owner (test)")

        let writeFailed = AuditOCSF.object(ConfigChangeAudit.failed(event), hostName: "h")
        #expect(writeFailed["state_id"] as? Int == 99)
        #expect(writeFailed["severity_id"] as? Int == 3)
        #expect(writeFailed["status_detail"] as? String == "write failed; may be partially applied")
        var invalid = ConfigChangeAudit.event(.policyManaged, subject: "Acme", detail: ["change": "verification-failed"])
        invalid.decision = .failed
        invalid.reason = "signature does not verify"
        let bundle = AuditOCSF.object(invalid, hostName: "h")
        #expect(bundle["class_uid"] as? Int == 5019)
        #expect(bundle["state"] as? String == "verification-failed")
        #expect(bundle["status_detail"] as? String == "signature does not verify")
    }
}
