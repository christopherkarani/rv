import Foundation
import RVDomain
import RVIPC
import Testing
@testable import RVService

/// Plan piece 1.2 on the operator wire: the wall travels from the proposal
/// to the description the owner reviews, and rvd refuses a description
/// whose wall is not the one asked for.
@Suite("Operator wall")
struct OperatorWallTests {
    static let digest = String(repeating: "a", count: 64)
    static let image = "ghcr.io/x/rv-agent@sha256:" + String(repeating: "c", count: 64)

    let binding = LiveHostBinding(
        workspace: WorkspaceSessionID(rawValue: UUID()), host: WorkspaceHostID(),
        generation: WorkspaceHostGeneration(), connectionID: UUID())
    let requestID = UUID()

    func description(
        target: WorkspaceLaunchKind = .named, vmImage: String? = nil, guest: String? = nil
    ) -> HostPreparedDescriptionDTO {
        HostPreparedDescriptionDTO(
            workspaceSessionID: binding.workspace.rawValue, hostID: binding.host.rawValue,
            generation: binding.generation.rawValue, preparedID: UUID(), requestID: requestID,
            target: target, definitionID: target == .named ? "claude" : nil,
            revisionDigest: target == .named ? Self.digest : nil,
            executable: "/opt/homebrew/bin/claude",
            expectedDigest: target == .named ? nil : Self.digest,
            workingDirectory: "/p", arguments: [], io: .discard,
            environmentPolicy: vmImage == nil ? "containedProjectionV1" : "guestProjectionV1",
            intentDigestHex: Self.digest, environmentDigestHex: Self.digest,
            preparedAt: Date(timeIntervalSince1970: 0), expiresAt: Date(timeIntervalSince1970: 60),
            vmImage: vmImage, guestExecutable: guest)
    }

    func verify(_ dto: HostPreparedDescriptionDTO, asked: WorkspaceLaunchWallKind) -> Bool {
        (try? WorkspaceOperatorCeremonyService.verifiedBindings(
            dto, requestID: requestID, binding: binding, requestedWall: asked)) != nil
    }

    @Test func descriptionWallFollowsItsVMFields() {
        #expect(description().wall == .cage)
        #expect(description(vmImage: Self.image, guest: "/usr/local/bin/claude").wall == .linuxVM)
        #expect(description(vmImage: Self.image).wall == nil)
        #expect(description(guest: "/usr/local/bin/claude").wall == nil)
    }

    @Test func aVMDescriptionVerifiesOnlyWhenAVMWasAsked() {
        let boxed = description(vmImage: Self.image, guest: "/usr/local/bin/claude")
        #expect(verify(boxed, asked: .linuxVM))
        #expect(verify(boxed, asked: .cage) == false)
        #expect(verify(description(), asked: .linuxVM) == false)
        #expect(verify(description(), asked: .cage))
    }

    @Test func malformedVMDescriptionsAreRefused() {
        #expect(verify(description(vmImage: Self.image), asked: .linuxVM) == false)
        #expect(verify(description(vmImage: Self.image, guest: "claude"), asked: .linuxVM) == false)
        #expect(verify(description(vmImage: "-x", guest: "/usr/local/bin/claude"), asked: .linuxVM) == false)
        #expect(verify(description(target: .custom, vmImage: Self.image, guest: "/usr/local/bin/x"), asked: .linuxVM) == false)
    }

    @Test func cageWireBytesAreUnchangedAndVMRoundTrips() throws {
        let cage = ProposeLaunchParams(workspace: "/w", kind: .named, definitionID: "d")
        let cageJSON = String(decoding: try IPCJSON.encode(cage), as: UTF8.self)
        #expect(cageJSON.contains("wall") == false)
        let boxed = ProposeLaunchParams(workspace: "/w", kind: .named, definitionID: "d", wall: .linuxVM)
        let decoded = try IPCJSON.decode(ProposeLaunchParams.self, from: try IPCJSON.encode(boxed))
        #expect(decoded.wall == .linuxVM)
        let request = HostPrepareRequestDTO(
            requestID: UUID(), kind: .named, definitionID: "d", executable: nil,
            expectedDigest: nil, arguments: [], io: .discard, wall: .linuxVM)
        #expect(try IPCJSON.decode(HostPrepareRequestDTO.self, from: try IPCJSON.encode(request)) == request)
        let dto = description(vmImage: Self.image, guest: "/usr/local/bin/claude")
        #expect(try IPCJSON.decode(HostPreparedDescriptionDTO.self, from: try IPCJSON.encode(dto)) == dto)
    }

    @Test func unknownRefusalStillDecodesAndWallUnavailableIsNamed() throws {
        let data = Data(#"{"error":"wallUnavailable"}"#.utf8)
        #expect(try IPCJSON.decode(HostPrepareResponseDTO.self, from: data).error == .wallUnavailable)
    }
}
