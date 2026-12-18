import Foundation
import Testing
@testable import RVIsolation

/// N20, 14 Dec: folders rv renamed aside for a box (`.rv-saved-<token>`)
/// that no box or attached image claims any more are found, read-only.
struct ParkedSavedFolderTests {
    static let home = "/Users/c"
    static let listing: [String: [String]] = [
        home: [
            ".rv-saved-2E521242F740", ".rv-saved-9014AEF55102", ".rv-saved-OPEN1",
            ".rv-saved-2E521242F740.rv-orphan", "rv_test", ".rv-saved-", ".rv-saved-FILE",
        ],
        "/Users/c/code": [".rv-saved-B1CC"],
    ]

    static func find(claimed: Set<String>?) -> [ParkedSavedFolder] {
        ParkedSavedFolder.find(
            listing: listing, claimedTokens: claimed,
            isDirectory: { $0.hasSuffix("FILE") == false }, modified: { _ in nil })
    }

    @Test func unclaimedSavedFoldersAreParked() {
        #expect(Self.find(claimed: ["OPEN1"]).map(\.path) == [
            "/Users/c/.rv-saved-2E521242F740", "/Users/c/.rv-saved-9014AEF55102", "/Users/c/code/.rv-saved-B1CC",
        ])
    }

    /// A box that may still be open owns its folder: unknown claims find nothing.
    @Test func unknownClaimsFindNothing() {
        #expect(Self.find(claimed: nil).isEmpty)
    }

    @Test func tokensComeFromFolderAndImageNames() {
        #expect(ParkedSavedFolder.token(".rv-saved-ABC") == "ABC")
        #expect(ParkedSavedFolder.token(".rv-saved-ABC.rv-orphan") == nil)
        #expect(ParkedSavedFolder.token(".rv-saved-") == nil)
        #expect(ParkedSavedFolder.token("rv_test") == nil)
        #expect(ParkedSavedFolder.imageToken("/tmp/x/rv-inode-ABC.sparseimage") == "ABC")
        #expect(ParkedSavedFolder.imageToken("rv-inode-.sparseimage") == nil)
        #expect(ParkedSavedFolder.imageToken("other.sparseimage") == nil)
    }
}
