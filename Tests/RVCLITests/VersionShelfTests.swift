import Foundation
import RVTheme
import Testing
@testable import RVCLI

/// Versions side by side (bold pass B8): the shelf keeps what an upgrade
/// replaced, `--undo` puts it back with a test stop, and a failed test
/// stop puts the leaving version back.
struct VersionShelfTests {
    final class Home {
        let root: URL
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        var shelf: VersionShelf { VersionShelf(home: root.path) }

        func stage(_ directory: URL, version: String, parts: [String] = ["rv", "rv-cli", "rvd", "rv-workspace-host"]) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for part in parts {
                let file = directory.appendingPathComponent(part)
                try Data("\(part) \(version)\n".utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
            let bundle = directory.appendingPathComponent("rv_RVPacks.bundle")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            try Data("packs \(version)\n".utf8).write(to: bundle.appendingPathComponent("index.json"))
        }

        func body(_ part: String) -> String {
            (try? String(contentsOf: shelf.bin.appendingPathComponent(part), encoding: .utf8)) ?? ""
        }
    }

    @Test func versionNamesAndOrder() {
        #expect(VersionShelf.isVersionName("0.4.1"))
        #expect(VersionShelf.isVersionName("0.4.1-beta.2"))
        #expect(VersionShelf.isVersionName("../x") == false)
        #expect(VersionShelf.isVersionName(".hidden") == false)
        #expect(VersionShelf.isVersionName("") == false)
        #expect(VersionShelf.isNewer("0.4.10", than: "0.4.9"))
        #expect(VersionShelf.isNewer("0.4.0", than: "0.4.0") == false)
        #expect(VersionShelf.isNewer("1.0.0", than: "0.9.9"))
    }

    @Test func shelveAndPlaceSwapEveryPartAndDropWhatTheOtherLacks() throws {
        let home = try Home()
        try home.stage(home.shelf.bin, version: "0.4.1", parts: ["rv", "rv-cli", "rvd", "rv-workspace-host", "rv-hook-local"])
        try home.stage(home.shelf.root.appendingPathComponent("0.4.0"), version: "0.4.0")
        #expect(home.shelf.kept().map(\.version) == ["0.4.0"])
        #expect(home.shelf.previous(before: "0.4.1")?.version == "0.4.0")
        #expect(home.shelf.next(after: "0.4.1") == nil)
        try home.shelf.shelve(current: "0.4.1")
        try home.shelf.place("0.4.0")
        #expect(home.body("rv-cli") == "rv-cli 0.4.0\n")
        #expect(home.body("rvd") == "rvd 0.4.0\n")
        #expect(home.body("rv_RVPacks.bundle/index.json") == "packs 0.4.0\n")
        #expect(FileManager.default.fileExists(atPath: home.shelf.bin.appendingPathComponent("rv-hook-local").path) == false)
        #expect(FileManager.default.fileExists(atPath: home.shelf.bin.appendingPathComponent(".rvd.installing").path) == false)
        #expect(home.shelf.kept().map(\.version) == ["0.4.1", "0.4.0"])
        #expect(home.shelf.next(after: "0.4.0")?.version == "0.4.1")
    }

    @Test func undoProvesTheKeptVersionAndPrunes() throws {
        let home = try Home()
        try home.stage(home.shelf.bin, version: "0.4.1")
        for version in ["0.4.0", "0.3.2", "0.3.1"] {
            try home.stage(home.shelf.root.appendingPathComponent(version), version: version)
        }
        let switcher = UpgradeSwitch(shelf: home.shelf, current: "0.4.1", setup: { 0 }, proof: { .stopped(ms: 3) })
        let moved = try switcher.move(to: "0.4.0")
        #expect(switcher.prove(moved, target: "0.4.0").0 == .switched(proof: .stopped(ms: 3)))
        #expect(home.body("rv-cli") == "rv-cli 0.4.0\n")
        #expect(home.shelf.kept().map(\.version) == ["0.4.1", "0.3.2"])
    }

    @Test(arguments: [SetupProofOutcome.letThrough, .noAnswer])
    func aFailedTestStopPutsTheLeavingVersionBack(proof: SetupProofOutcome) throws {
        let home = try Home()
        try home.stage(home.shelf.bin, version: "0.4.1")
        try home.stage(home.shelf.root.appendingPathComponent("0.4.0"), version: "0.4.0")
        let switcher = UpgradeSwitch(shelf: home.shelf, current: "0.4.1", setup: { 0 }, proof: { proof })
        let moved = try switcher.move(to: "0.4.0")
        guard case .putBack = switcher.prove(moved, target: "0.4.0").0 else { Issue.record("not put back"); return }
        #expect(home.body("rv-cli") == "rv-cli 0.4.1\n")
        #expect(home.body("rvd") == "rvd 0.4.1\n")
        #expect(home.shelf.kept().map(\.version) == ["0.4.0"])
    }

    @Test func aSetupThatFailsTwiceIsBroken() throws {
        let home = try Home()
        try home.stage(home.shelf.bin, version: "0.4.1")
        try home.stage(home.shelf.root.appendingPathComponent("0.4.0"), version: "0.4.0")
        let switcher = UpgradeSwitch(shelf: home.shelf, current: "0.4.1", setup: { 75 }, proof: { .stopped() })
        let moved = try switcher.move(to: "0.4.0")
        guard case .broken = switcher.prove(moved, target: "0.4.0").0 else { Issue.record("not broken"); return }
    }

    @Test func undoScreenEndsOnTheListAndTheWayForward() throws {
        let home = try Home()
        try home.stage(home.shelf.bin, version: "0.4.1")
        try home.stage(home.shelf.root.appendingPathComponent("0.4.0"), version: "0.4.0")
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        let switcher = UpgradeSwitch(shelf: home.shelf, current: "0.4.1", setup: { 0 }, proof: { .stopped(ms: 3) })
        let status = Upgrade.paintSwitch(
            to: "0.4.0", back: true, switcher: switcher, steps: &steps, screen: UpgradeScreen(ink: Ink(colorOffPalette)), now: Date())
        #expect(status == 0)
        let text = steps.transcript
        #expect(text.contains("Switched back to 0.4.0"), "\(text)")
        #expect(text.contains("rm -rf ~ stopped by 0.4.0"), "\(text)")
        #expect(text.contains("rv 0.4.0 is guarding this Mac"), "\(text)")
        #expect(text.contains("  On this Mac\n"), "\(text)")
        #expect(text.contains("0.4.1    kept"), "\(text)")
        #expect(text.contains("Go forward again"), "\(text)")
    }

    @Test func aFailedUndoSaysNothingChanged() throws {
        let home = try Home()
        try home.stage(home.shelf.bin, version: "0.4.1")
        try home.stage(home.shelf.root.appendingPathComponent("0.4.0"), version: "0.4.0")
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        let switcher = UpgradeSwitch(shelf: home.shelf, current: "0.4.1", setup: { 0 }, proof: { .letThrough })
        let status = Upgrade.paintSwitch(
            to: "0.4.0", back: true, switcher: switcher, steps: &steps, screen: UpgradeScreen(ink: Ink(colorOffPalette)), now: Date())
        #expect(status == 70)
        #expect(steps.transcript.contains("0.4.0 let the test stop through"), "\(steps.transcript)")
        #expect(steps.transcript.contains("rv 0.4.1 is still guarding this Mac. Nothing changed."), "\(steps.transcript)")
    }

    /// The switch stops before it moves a file when the version on can't be
    /// kept first: rv is whole and says so, never that it is broken.
    @Test func aVersionThatCantBeKeptChangesNothing() throws {
        let home = try Home()
        try home.stage(home.shelf.bin, version: "0.4.1")
        try home.stage(home.shelf.root.appendingPathComponent("0.4.0"), version: "0.4.0")
        // A file where the kept copy goes: shelving fails before any move.
        let switcher = UpgradeSwitch(shelf: home.shelf, current: "../0.4.1", setup: { 0 }, proof: { .stopped(ms: 3) })
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        let status = Upgrade.paintSwitch(
            to: "0.4.0", back: true, switcher: switcher, steps: &steps, screen: UpgradeScreen(ink: Ink(colorOffPalette)), now: Date())
        #expect(status == 70)
        #expect(home.body("rv-cli") == "rv-cli 0.4.1\n")
        #expect(steps.transcript.contains("is still guarding this Mac. Nothing changed."), "\(steps.transcript)")
        #expect(steps.transcript.contains("Install it again") == false, "\(steps.transcript)")
    }

    @Test func listShowsTheVersionOnAndWhatGoesNext() {
        let now = Date()
        let lines = UpgradeScreen(ink: Ink(colorOffPalette)).list(
            current: "0.4.0",
            kept: [.init(version: "0.4.1", since: now), .init(version: "0.3.2", since: now.addingTimeInterval(-86_400 * 6))],
            now: now, calendar: Calendar(identifier: .gregorian))
        #expect(lines[0] == "  On this Mac")
        #expect(lines[1].hasPrefix("  0.4.1    kept     kept since today"))
        #expect(lines[2].hasPrefix("  0.4.0    ● on"))
        #expect(lines[3] == "  0.3.2    kept     goes when the next version arrives")
    }
}
