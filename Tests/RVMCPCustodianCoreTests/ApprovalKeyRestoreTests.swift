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

    static let digestA = String(repeating: "a", count: 64)
    static let digestB = String(repeating: "b", count: 64)
    static let macA = String(repeating: "1", count: 64)
    static let macB = String(repeating: "2", count: 64)
    static let keyOne = String(repeating: "e", count: 64)
    static let keyTwo = String(repeating: "f", count: 64)

    @Test func onlyMCPJSONSignaturesAreKeptGrantsAndCodesAlwaysReadTheKey() {
        #expect(ApprovalCheckedMACs.slot(.mcpJSON, [Self.digestA]) != nil)
        for purpose in [MCPMACPurpose.grant, .code, .argumentKeys] {
            #expect(ApprovalCheckedMACs.slot(purpose, ["x", Self.digestA]) == nil)
            #expect(ApprovalCheckedMACs.recording(
                Self.macA, purpose: purpose, fields: ["x", Self.digestA], keyID: Self.keyOne, in: nil) == nil)
        }
        #expect(ApprovalCheckedMACs.slot(.mcpJSON, []) == nil)
    }

    @Test func theNewestSignatureMatchesAndAnOlderOnePutBackDoesNot() throws {
        let first = try #require(ApprovalCheckedMACs.recording(
            Self.macA, purpose: .mcpJSON, fields: [Self.digestA], keyID: Self.keyOne, in: nil))
        #expect(ApprovalCheckedMACs.matches(first, candidate: Self.macA, purpose: .mcpJSON, fields: [Self.digestA]))
        // Same slot, different digest: not this signature.
        #expect(ApprovalCheckedMACs.matches(first, candidate: Self.macA, purpose: .mcpJSON, fields: [Self.digestB]) == false)
        let second = try #require(ApprovalCheckedMACs.recording(
            Self.macB, purpose: .mcpJSON, fields: [Self.digestB], keyID: Self.keyOne, in: first))
        #expect(ApprovalCheckedMACs.matches(second, candidate: Self.macB, purpose: .mcpJSON, fields: [Self.digestB]))
        // mcp.json signed earlier and restored: it asks again.
        #expect(ApprovalCheckedMACs.matches(second, candidate: Self.macA, purpose: .mcpJSON, fields: [Self.digestA]) == false)
        // Tool pins (domain + digest) keep their own slot.
        let pins = try #require(ApprovalCheckedMACs.recording(
            Self.macA, purpose: .mcpJSON, fields: ["tool-pins", Self.digestA], keyID: Self.keyOne, in: second))
        #expect(ApprovalCheckedMACs.matches(pins, candidate: Self.macB, purpose: .mcpJSON, fields: [Self.digestB]))
        #expect(ApprovalCheckedMACs.matches(pins, candidate: Self.macA, purpose: .mcpJSON, fields: ["tool-pins", Self.digestA]))
        #expect(ApprovalCheckedMACs.recording(
            Self.macA, purpose: .mcpJSON, fields: ["tool-pins", Self.digestA], keyID: Self.keyOne, in: pins) == nil)
    }

    @Test func aDifferentKeyStartsTheStoreOver() throws {
        let old = try #require(ApprovalCheckedMACs.recording(
            Self.macA, purpose: .mcpJSON, fields: [Self.digestA], keyID: Self.keyOne, in: nil))
        let fresh = try #require(ApprovalCheckedMACs.recording(
            Self.macB, purpose: .mcpJSON, fields: ["tool-pins", Self.digestB], keyID: Self.keyTwo, in: old))
        #expect(fresh.keyID == Self.keyTwo)
        #expect(ApprovalCheckedMACs.matches(fresh, candidate: Self.macA, purpose: .mcpJSON, fields: [Self.digestA]) == false)
    }

    @Test func theStoreRoundTripsAndRefusesAnythingMalformed() throws {
        let store = try #require(ApprovalCheckedMACs.recording(
            Self.macA, purpose: .mcpJSON, fields: [Self.digestA], keyID: Self.keyOne, in: nil))
        #expect(ApprovalCheckedMACs.decode(ApprovalCheckedMACs.encode(store)) == store)
        #expect(ApprovalCheckedMACs.decode(nil) == nil)
        #expect(ApprovalCheckedMACs.decode(Data("key short\n".utf8)) == nil)
        #expect(ApprovalCheckedMACs.decode(Data("key \(Self.keyOne)\nnot an entry\n".utf8)) == nil)
        #expect(ApprovalCheckedMACs.matches(nil, candidate: Self.macA, purpose: .mcpJSON, fields: [Self.digestA]) == false)
    }
}
