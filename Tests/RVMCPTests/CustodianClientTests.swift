import Foundation
import Synchronization
import Testing
@testable import RVMCP

@Suite("MCP custodian client seam")
struct CustodianClientTests {
    static func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rv-mcp-custodian-\(UUID().uuidString)")
    }

    @Test func unreachableCustodianFailsClosed() {
        let signing = MCPApprovalSigning.custodian(transport: { _ in nil })
        #expect(signing.honorsGrants)
        #expect(signing.status() == .unavailable)
        #expect(signing.mac(.grant, ["a"], true) == nil)
        #expect(signing.verify("00", .grant, ["a"]) == .noKey)
    }

    @Test func custodianErrorsFailClosed() {
        let signing = MCPApprovalSigning.custodian(transport: { _ in .error(.unauthorized) })
        #expect(signing.status() == .unavailable)
        #expect(signing.mac(.grant, ["a"], true) == nil)
        #expect(signing.verify("00", .grant, ["a"]) == .noKey)
    }

    @Test func mismatchedResponsesFailClosed() {
        let signing = MCPApprovalSigning.custodian(transport: { _ in .status(.enrolled) })
        #expect(signing.mac(.grant, ["a"], true) == nil)
        #expect(signing.verify("00", .grant, ["a"]) == .noKey)
    }

    @Test func verifyTriStatePassesThrough() {
        let unknown = MCPApprovalSigning.custodian(transport: { _ in .verify(nil) })
        #expect(unknown.verify("00", .grant, ["a"]) == .noKey)
        let forged = MCPApprovalSigning.custodian(transport: { _ in .verify(false) })
        #expect(forged.verify("00", .grant, ["a"]) == .forged)
        let valid = MCPApprovalSigning.custodian(transport: { _ in .verify(true) })
        #expect(valid.verify("00", .grant, ["a"]) == .valid)
    }

    @Test func oversizedRequestsNeverReachTheCustodian() {
        let calls = Mutex(0)
        let signing = MCPApprovalSigning.custodian(transport: { _ in
            calls.withLock { $0 += 1 }
            return .mac("should-not-happen")
        })
        #expect(signing.mac(.grant, (0..<17).map { "f\($0)" }, true) == nil)
        #expect(signing.mac(.grant, [String(repeating: "x", count: 65 * 1024)], true) == nil)
        #expect(signing.verify(String(repeating: "x", count: 129), .grant, ["a"]) == .noKey)
        #expect(calls.withLock { $0 } == 0)
    }

    @Test func beginFreshAuthRoundTripsAndMarksPresenceAtSigning() {
        let resets = Mutex(0)
        let key = [UInt8](repeating: 7, count: 32)
        let backing = MCPApprovalSigning.inProcess(
            status: { .enrolled },
            load: { MCPSigner(key: key) },
            loadOrCreate: { MCPSigner(key: key) },
            beginFreshAuth: { resets.withLock { $0 += 1 } })
        let service = MCPCustodianKeyService(signing: backing)
        let signing = MCPApprovalSigning.custodian(transport: service.transport)

        #expect(signing.presenceAtSigning)
        signing.beginFreshAuth()
        #expect(resets.withLock { $0 } == 1)
        #expect(MCPApprovalSigning.unavailable.presenceAtSigning == false)
        #expect(MCPApprovalSigning.file(configDirectory: Self.scratch()).presenceAtSigning == false)
    }

    /// The Touch ID sheet's words travel inside the signature's own request,
    /// so the custodian ends its window and reads the key in one step;
    /// words it would refuse still sign fresh, in its own words.
    @Test func theSheetsWordsTravelWithTheSignatureItAsksFor() throws {
        let said = Mutex<[String]>([])
        let key = [UInt8](repeating: 7, count: 32)
        let backing = MCPApprovalSigning(
            status: { .enrolled },
            mac: { purpose, fields, _ in
                said.withLock { $0.append("mac") }
                return MCPSigner(key: key)?.mac(purpose.rawValue, fields)
            },
            verify: { _, _, _ in .noKey },
            beginFreshAuth: { said.withLock { $0.append("reset") } },
            beginFreshAuthSaying: { reason in said.withLock { $0.append("reset: \(reason)") } })
        let signing = MCPApprovalSigning.custodian(transport: MCPCustodianKeyService(signing: backing).transport)

        signing.beginFreshAuthSaying("trust your MCP servers")
        #expect(signing.mac(.mcpJSON, ["d"], true) != nil)
        #expect(signing.mac(.mcpJSON, ["d"], true) != nil)
        #expect(said.withLock { $0 } == ["reset", "reset: trust your MCP servers", "mac", "mac"])

        said.withLock { $0 = [] }
        signing.beginFreshAuthSaying("trust\nyour MCP servers")
        #expect(signing.mac(.mcpJSON, ["d"], true) != nil)
        #expect(said.withLock { $0 } == ["reset", "reset: \(MCPCustodianWire.defaultFreshReason)", "mac"])

        let service = MCPCustodianKeyService(signing: backing)
        #expect(service.handle(.beginFreshAuth(reason: "a\u{202E}b")) == .error(.badRequest))
        #expect(service.handle(.mac(purpose: .grant, fields: ["a"], createIfMissing: true, freshReason: String(
            repeating: "x", count: MCPCustodianWire.maximumReasonCharacters + 1))) == .error(.badRequest))

        // Requests without words are the same bytes as before they existed.
        let plain = try JSONEncoder().encode(MCPCustodianRequest.beginFreshAuth())
        #expect(String(decoding: plain, as: UTF8.self) == #"{"beginFreshAuth":{}}"#)
        #expect(try JSONDecoder().decode(MCPCustodianRequest.self, from: Data(#"{"beginFreshAuth":{}}"#.utf8))
            == .beginFreshAuth(reason: nil))
    }

    /// Where key use asks nothing (a key file, a test fake), words just end the window.
    @Test func withoutASheetTheWordsJustEndTheWindow() {
        let resets = Mutex(0)
        let signing = MCPApprovalSigning(
            status: { .enrolled }, mac: { _, _, _ in nil }, verify: { _, _, _ in .noKey },
            beginFreshAuth: { resets.withLock { $0 += 1 } })
        signing.beginFreshAuthSaying("trust your MCP servers")
        #expect(resets.withLock { $0 } == 1)
    }

    @Test func custodianServiceRejectsBadRequests() {
        let service = MCPCustodianKeyService(signing: .unavailable)
        #expect(service.handle(.mac(purpose: .grant, fields: (0..<17).map { "f\($0)" }, createIfMissing: true)) == .error(.badRequest))
    }

    @Test func roundTripThroughInProcessCustodianNeverCreatesOnVerify() throws {
        let directory = Self.scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = MCPCustodianKeyService(signing: .file(configDirectory: directory))
        let signing = MCPApprovalSigning.custodian(transport: service.transport)
        let keyURL = directory.appendingPathComponent(MCPApprovalKeyIdentity.fileName)

        #expect(signing.status() == .notEnrolled)
        #expect(signing.verify("00", .grant, ["a"]) == .noKey)
        #expect(signing.mac(.grant, ["a"], false) == nil)
        #expect(FileManager.default.fileExists(atPath: keyURL.path) == false)

        let mac = try #require(signing.mac(.grant, ["a"], true))
        #expect(signing.status() == .enrolled)
        #expect(signing.verify(mac, .grant, ["a"]) == .valid)
        #expect(signing.verify(mac, .grant, ["b"]) == .forged)
        #expect(signing.verify(String(mac.dropLast()), .grant, ["a"]) == .forged)
        #expect(signing.verify(nil, .grant, ["a"]) == .forged)
    }

    @Test func wirePayloadsCarryNoKeyMaterial() throws {
        let key = [UInt8](repeating: 7, count: 32)
        let backend = MCPApprovalSigning.inProcess(
            load: { MCPSigner(key: key) }, loadOrCreate: { MCPSigner(key: key) })
        let service = MCPCustodianKeyService(signing: backend)
        let request = MCPCustodianRequest.mac(purpose: .grant, fields: ["a"], createIfMissing: true)
        let response = service.handle(request)
        let encoder = JSONEncoder()
        let keyHex = key.map { String(format: "%02x", $0) }.joined()
        let requestText = try String(decoding: encoder.encode(request), as: UTF8.self)
        let responseText = try String(decoding: encoder.encode(response), as: UTF8.self)
        #expect(requestText.contains(keyHex) == false)
        #expect(responseText.contains(keyHex) == false)
        // The response MAC equals what the in-process signer would produce:
        // key bytes stayed inside the service.
        let expected = try #require(MCPSigner(key: key)).mac("grant", ["a"])
        #expect(response == .mac(expected))
    }
}
