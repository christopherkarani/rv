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

    /// 19 Dec: the old name is only ever a sibling with an ordinary name.
    @Test func theOldNameIsASiblingOnly() {
        let saved = "/Users/c/.rv-saved-2E52"
        #expect(ParkedSavedFolder.original(saved: saved, recorded: "/Users/c/rv_test", marker: nil) == "/Users/c/rv_test")
        #expect(ParkedSavedFolder.original(saved: saved, recorded: nil, marker: "/Users/c/site\n") == "/Users/c/site")
        #expect(ParkedSavedFolder.original(saved: saved, recorded: "/Users/c/a", marker: "/Users/c/b") == "/Users/c/a")
        #expect(ParkedSavedFolder.original(saved: saved, recorded: "/Users/other/rv_test", marker: nil) == nil)
        #expect(ParkedSavedFolder.original(saved: saved, recorded: "/Users/c/x/../../etc", marker: nil) == nil)
        #expect(ParkedSavedFolder.original(saved: saved, recorded: "/Users/c/.rv-saved-99", marker: nil) == nil)
        #expect(ParkedSavedFolder.original(saved: saved, recorded: "", marker: nil) == nil)
    }

    @Test func aFreeOldNameIsMarked() {
        let found = ParkedSavedFolder.find(
            listing: ["/Users/c": [".rv-saved-A", ".rv-saved-B", ".rv-saved-C"]], claimedTokens: [],
            isDirectory: { _ in true }, modified: { _ in nil },
            original: { path in
                switch path {
                case "/Users/c/.rv-saved-A": ("/Users/c/a", false)
                case "/Users/c/.rv-saved-B": ("/Users/c/b", true)
                default: nil
                }
            },
            isFree: { $0 != "/Users/c/b" })
        #expect(found.map(\.originalFree) == [true, false, false])
        #expect(found.map(\.original) == ["/Users/c/a", "/Users/c/b", nil])
        #expect(found.map(\.guessed) == [false, true, false])
    }

    /// 19 Dec: Chris's set-aside folders predate rv's records; their git
    /// remote names them.
    @Test func aGitRemoteNamesTheFolder() {
        let config = "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = git@github.com:me/Hive.git\n"
        #expect(ParkedSavedFolder.remoteName(gitConfig: config) == "Hive")
        #expect(ParkedSavedFolder.remoteName(gitConfig: "\turl = https://github.com/me/Clank/\n") == "Clank")
        #expect(ParkedSavedFolder.remoteName(gitConfig: "\turl = https://h/me/..\n") == nil)
        #expect(ParkedSavedFolder.remoteName(gitConfig: "\turl = https://h/me/a b\n") == nil)
        #expect(ParkedSavedFolder.remoteName(gitConfig: "[core]\n") == nil)
        #expect(ParkedSavedFolder.remoteName(gitConfig: "\turlx = https://h/x\n") == nil)
    }

    /// Hive and Clank had no remote, only a Package.swift.
    @Test func aSwiftPackageNamesTheFolder() {
        let manifest = "// swift-tools-version:6.0\nimport PackageDescription\nlet package = Package(\n    name: \"Hive\",\n    targets: []\n)\n"
        #expect(ParkedSavedFolder.packageName(manifest: manifest) == "Hive")
        #expect(ParkedSavedFolder.packageName(manifest: "let p = Package(name: \"../x\")") == nil)
        #expect(ParkedSavedFolder.packageName(manifest: "let p = Package(name: nameVar)") == nil)
        #expect(ParkedSavedFolder.packageName(manifest: "let p = 1") == nil)
    }

    /// 19 Dec: an `rv-microvm hold` is a box's VM still on.
    @Test func aMicroVMHoldIsRead() {
        let argv = ["/Users/c/.local/bin/rv-microvm", "hold", "--root", "/r", "--workspace", "/Users/c/rv-qa-box-pi",
                    "--cpus", "2", "--memory-mib", "2048", "--ready-fd", "3"]
        #expect(BoxVMHold.parse(pid: 9, executable: "/Users/c/.local/bin/rv-microvm", arguments: argv)
            == BoxVMHold(pid: 9, workspace: "/Users/c/rv-qa-box-pi", memoryMiB: 2048, root: "/r"))
        #expect(BoxVMHold.parse(pid: 9, executable: "/x/rv-microvm", arguments: ["/x/rv-microvm", "prepare"]) == nil)
        #expect(BoxVMHold.parse(pid: 9, executable: "/x/other", arguments: ["/x/other", "hold"]) == nil)
    }

    #if os(macOS)
    /// 19 Dec: a torn or corrupt lifecycle log may hide a run that never
    /// finished, so it reads as not known (nothing is turned off).
    @Test func aDamagedLifecycleLogIsNotKnown() {
        #expect(WorkspaceHosts.lifecycleLogWhole(.missing))
        #expect(WorkspaceHosts.lifecycleLogWhole(.unreadable) == false)
        #expect(WorkspaceHosts.lifecycleLogWhole(.decoded(WorkspaceLifecycleLog.Read(records: [], tornTrailing: false, interiorCorruption: false))))
        #expect(WorkspaceHosts.lifecycleLogWhole(.decoded(WorkspaceLifecycleLog.Read(records: [], tornTrailing: true, interiorCorruption: false))) == false)
        #expect(WorkspaceHosts.lifecycleLogWhole(.decoded(WorkspaceLifecycleLog.Read(records: [], tornTrailing: false, interiorCorruption: true))) == false)
    }
    #endif
}
