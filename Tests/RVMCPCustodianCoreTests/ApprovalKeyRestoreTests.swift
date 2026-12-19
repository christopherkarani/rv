#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
import RVDomain
@testable import RVMCP
@testable import RVMCPCustodianCore

/// 19 Dec 2026: `~/.config/rv` was cleared but the approvals key stayed in
/// the keychain, so the key could never sign again and every `rv opencode`
/// start asked for Touch ID three times and saved nothing.
@Suite("Approvals key: missing enrollment, checked MACs")
struct ApprovalKeyRestoreTests {
    static func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-approvals-restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        chmod(url.path, 0o700)
        return url
    }

    let key = [UInt8](repeating: 9, count: 32)
    let anchor = [UInt8](repeating: 3, count: 32)
    var secret: Data { Data(MCPHex.encode(key).utf8) }
    var pin: String { RVDigest.sha256Hex(key) }

    @Test func aWholeKeychainPairWritesBackItsMissingEnrollment() throws {
        let directory = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(ApprovalKeyAccess.signer(secret: secret, anchor: anchor, pinnedFingerprint: pin, configDirectory: directory) == nil)
        #expect(ApprovalKeyAccess.restoreMissingEnrollment(
            secret: secret, anchor: anchor, pinnedFingerprint: pin, configDirectory: directory))
        let signer = try #require(ApprovalKeyAccess.signer(
            secret: secret, anchor: anchor, pinnedFingerprint: pin, configDirectory: directory))
        let expected = try #require(MCPSigner(key: key))
        #expect(signer.mac("enrollment", ["check"]) == expected.mac("enrollment", ["check"]))
    }

    @Test func aPresentEnrollmentIsNeverOverwrittenEvenWhenItDoesNotMatch() throws {
        let directory = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = try #require(ApprovalKeyEnrollment.issue(key: [UInt8](repeating: 4, count: 32), anchor: anchor))
        #expect(other.save(configDirectory: directory))
        #expect(ApprovalKeyAccess.restoreMissingEnrollment(
            secret: secret, anchor: anchor, pinnedFingerprint: pin, configDirectory: directory) == false)
        #expect(ApprovalKeyEnrollment.load(directory) == other)
        #expect(ApprovalKeyAccess.signer(secret: secret, anchor: anchor, pinnedFingerprint: pin, configDirectory: directory) == nil)
    }

    @Test func aKeyTheSealDoesNotPinIsNotEnrolled() throws {
        let directory = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let planted = Data(String(repeating: "ab", count: 32).utf8)
        #expect(ApprovalKeyAccess.restoreMissingEnrollment(
            secret: planted, anchor: anchor, pinnedFingerprint: pin, configDirectory: directory) == false)
        #expect(ApprovalKeyEnrollment.load(directory) == nil)
        #expect(ApprovalKeyAccess.restoreMissingEnrollment(
            secret: secret, anchor: [UInt8](repeating: 3, count: 31), pinnedFingerprint: pin,
            configDirectory: directory) == false)
        #expect(ApprovalKeyAccess.restoreMissingEnrollment(
            secret: secret, anchor: anchor, pinnedFingerprint: String(pin.dropLast()), configDirectory: directory) == false)
        #expect(ApprovalKeyEnrollment.load(directory) == nil)
    }

    @Test func aCheckedMACMatchesOnlyItsOwnPurposeFieldsAndKey() throws {
        let directory = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let verifyKey = try #require(MCPSigner(key: [UInt8](repeating: 7, count: 32)))
        let mac = String(repeating: "c", count: 64)
        let tag = ApprovalVerifiedMACs.tag(verifyKey, candidate: mac, purpose: "mcp-json", fields: ["d1"])
        #expect(ApprovalVerifiedMACs.contains(tag, configDirectory: directory) == false)
        ApprovalVerifiedMACs.record(tag, configDirectory: directory)
        #expect(ApprovalVerifiedMACs.contains(tag, configDirectory: directory))
        #expect(ApprovalVerifiedMACs.contains(
            ApprovalVerifiedMACs.tag(verifyKey, candidate: mac, purpose: "mcp-json", fields: ["d2"]),
            configDirectory: directory) == false)
        #expect(ApprovalVerifiedMACs.contains(
            ApprovalVerifiedMACs.tag(verifyKey, candidate: mac, purpose: "grant", fields: ["d1"]),
            configDirectory: directory) == false)
        let otherKey = try #require(MCPSigner(key: [UInt8](repeating: 8, count: 32)))
        #expect(ApprovalVerifiedMACs.contains(
            ApprovalVerifiedMACs.tag(otherKey, candidate: mac, purpose: "mcp-json", fields: ["d1"]),
            configDirectory: directory) == false)
        // Field boundaries are part of the tag.
        #expect(ApprovalVerifiedMACs.tag(verifyKey, candidate: mac, purpose: "a", fields: ["bc"])
            != ApprovalVerifiedMACs.tag(verifyKey, candidate: mac, purpose: "ab", fields: ["c"]))
        ApprovalVerifiedMACs.remove(directory)
        #expect(ApprovalVerifiedMACs.contains(tag, configDirectory: directory) == false)
    }

    @Test func linesWrittenByHandMatchNothingAndTheFileStaysBounded() throws {
        let directory = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let verifyKey = try #require(MCPSigner(key: [UInt8](repeating: 7, count: 32)))
        let forged = String(repeating: "0", count: 64)
        try Data((forged + "\nnot-a-tag\n").utf8).write(to: ApprovalVerifiedMACs.url(directory))
        chmod(ApprovalVerifiedMACs.url(directory).path, 0o600)
        let tag = ApprovalVerifiedMACs.tag(verifyKey, candidate: forged, purpose: "mcp-json", fields: [])
        #expect(ApprovalVerifiedMACs.contains(tag, configDirectory: directory) == false)
        for index in 0..<(ApprovalVerifiedMACs.maximumEntries + 20) {
            ApprovalVerifiedMACs.record(
                ApprovalVerifiedMACs.tag(verifyKey, candidate: "\(index)", purpose: "p", fields: []), configDirectory: directory)
        }
        #expect(ApprovalVerifiedMACs.entries(directory).count == ApprovalVerifiedMACs.maximumEntries)
        let newest = ApprovalVerifiedMACs.tag(
            verifyKey, candidate: "\(ApprovalVerifiedMACs.maximumEntries + 19)", purpose: "p", fields: [])
        #expect(ApprovalVerifiedMACs.contains(newest, configDirectory: directory))
        #expect(ApprovalVerifiedMACs.contains(
            ApprovalVerifiedMACs.tag(verifyKey, candidate: "0", purpose: "p", fields: []), configDirectory: directory) == false)
    }
}
