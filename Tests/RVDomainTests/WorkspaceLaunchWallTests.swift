import Foundation
import Testing
@testable import RVDomain

/// Plan piece 1.2: the wall is part of the reviewed intent.
@Suite("Workspace launch wall")
struct WorkspaceLaunchWallTests {
    static let pinned = "ghcr.io/x/rv-agent@sha256:" + String(repeating: "a", count: 64)

    func vm(image: String = Self.pinned, guest: String = "/usr/local/bin/claude") throws -> WorkspaceLaunchVM {
        try #require(WorkspaceLaunchVM(image: image, guestExecutable: guest))
    }

    func named(wall: WorkspaceLaunchWall) throws -> WorkspaceLaunchIntent {
        let definition = launchIntentTestDefinition()
        return try WorkspaceLaunchIntent.makeNamed(
            definition: definition,
            revision: AgentDefinitionRevision.resolve(definition),
            resolvedExecutable: "/bin/cat",
            workspaceSessionID: WorkspaceSessionID(rawValue: launchIntentUUID("01234567-89ab-cdef-0123-456789abcdef")),
            workingDirectory: "/tmp/identity-project",
            arguments: ["hello"],
            io: .discard,
            wall: wall
        ).get()
    }

    @Test func vmValidatesImageAndGuestPath() {
        #expect(WorkspaceLaunchVM(image: Self.pinned, guestExecutable: "/usr/local/bin/claude") != nil)
        #expect(WorkspaceLaunchVM(image: "", guestExecutable: "/usr/local/bin/claude") == nil)
        #expect(WorkspaceLaunchVM(image: "-flag", guestExecutable: "/usr/local/bin/claude") == nil)
        #expect(WorkspaceLaunchVM(image: "has space", guestExecutable: "/usr/local/bin/claude") == nil)
        #expect(WorkspaceLaunchVM(image: String(repeating: "a", count: 513), guestExecutable: "/x") == nil)
        #expect(WorkspaceLaunchVM(image: Self.pinned, guestExecutable: "claude") == nil)
        #expect(WorkspaceLaunchVM(image: Self.pinned, guestExecutable: "/usr/../bin/sh") == nil)
        #expect(WorkspaceLaunchVM(image: Self.pinned, guestExecutable: "/") == nil)
    }

    @Test func digestPinning() throws {
        #expect(try vm().isDigestPinned)
        #expect(try vm(image: "ghcr.io/x/rv-agent:2026.12.0").isDigestPinned == false)
        #expect(try vm(image: "ghcr.io/x/rv-agent@sha256:ABC").isDigestPinned == false)
    }

    @Test func defaultWallIsTheCageWithV1Bytes() throws {
        let implicit = try launchIntentNamed()
        let explicit = try named(wall: .cage)
        #expect(implicit.wall == .cage)
        #expect(implicit.environment == .containedProjectionV1)
        #expect(implicit.canonicalBytes == explicit.canonicalBytes)
        // The v1 layout ends with the environment byte: nothing follows.
        #expect(implicit.canonicalBytes.last == WorkspaceLaunchCanonical.environmentContainedProjectionV1)
    }

    @Test func vmWallAppendsATaggedSection() throws {
        let cage = try named(wall: .cage)
        let guest = try vm()
        let boxed = try named(wall: .linuxVM(guest))
        #expect(boxed.environment == .guestProjectionV1)
        var expected = Array(cage.canonicalBytes.dropLast())
        expected.append(WorkspaceLaunchCanonical.environmentGuestProjectionV1)
        expected.append(WorkspaceLaunchCanonical.wallLinuxVM)
        WorkspaceLaunchCanonical.appendString(&expected, guest.image)
        WorkspaceLaunchCanonical.appendString(&expected, guest.guestExecutable)
        #expect(boxed.canonicalBytes == expected)
        #expect(boxed.canonicalDigest != cage.canonicalDigest)
    }

    @Test func differentImagesOrGuestPathsAreDifferentIntents() throws {
        let a = try named(wall: .linuxVM(vm()))
        let b = try named(wall: .linuxVM(vm(image: "ghcr.io/x/rv-agent@sha256:" + String(repeating: "b", count: 64))))
        let c = try named(wall: .linuxVM(vm(guest: "/usr/local/bin/codex")))
        #expect(Set([a.canonicalDigest, b.canonicalDigest, c.canonicalDigest]).count == 3)
    }

    @Test func customIntentsCarryTheWallToo() throws {
        for wall in [WorkspaceLaunchWall.cage, .linuxVM(try vm())] {
            let intent = try WorkspaceLaunchIntent.makeCustom(
                executable: "/bin/x", expectedContentDigestSHA256: String(repeating: "c", count: 64),
                workspaceSessionID: WorkspaceSessionID(rawValue: UUID()), workingDirectory: "/w",
                arguments: [], io: .discard, wall: wall
            ).get()
            #expect(intent.wall == wall)
            #expect(intent.auditSummary.wall == wall)
        }
    }

    @Test func summaryShowsTheWallTheOwnerApproves() throws {
        let guest = try vm()
        let summary = try named(wall: .linuxVM(guest)).auditSummary
        #expect(summary.wall == .linuxVM(guest))
        #expect(summary.wall.kind == .linuxVM)
        #expect(summary.environment == .guestProjectionV1)
    }

    @Test func wallKindWireStrings() throws {
        #expect(WorkspaceLaunchWallKind.allCases.map(\.rawValue) == ["cage", "linuxVM"])
        let decoded = try JSONDecoder().decode([WorkspaceLaunchWallKind].self, from: Data(#"["cage","linuxVM"]"#.utf8))
        #expect(decoded == [.cage, .linuxVM])
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode([WorkspaceLaunchWallKind].self, from: Data(#"["macVM"]"#.utf8))
        }
    }
}
