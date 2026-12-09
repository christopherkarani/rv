import Foundation
import RVDomain
import RVIsolation
import Testing
@testable import RVCLI

/// Box-first 7.7 (wall choice for Mac-only projects) and the cage's start
/// lines for 7.3 and 7.4.
@Suite("BoxCageChoice")
struct BoxCageChoiceTests {
    private let xcode = MacOnlyProject.Evidence.xcodeProject("App.xcodeproj")

    @Test func aMacOnlyProjectTakesTheCageAndSaysWhy() {
        let choice = BoxPlan.wallChoice(requested: nil, macOnly: xcode, fallback: .linux)
        #expect(choice.wall == .cage)
        #expect(choice.line
            == "  ◐ wall      cage, because this is an Xcode project (App.xcodeproj): the Linux box can't run Xcode")
    }

    @Test func anyOtherProjectKeepsTheFallback() {
        #expect(BoxPlan.wallChoice(requested: nil, macOnly: nil, fallback: .linux)
            == BoxWallChoice(wall: .linux, line: nil))
        #expect(BoxPlan.wallChoice(requested: nil, macOnly: nil, fallback: .cage)
            == BoxWallChoice(wall: .cage, line: nil))
    }

    /// Nothing was overridden, so there is nothing to explain.
    @Test func aCageFallbackNeedsNoLine() {
        #expect(BoxPlan.wallChoice(requested: nil, macOnly: xcode, fallback: .cage)
            == BoxWallChoice(wall: .cage, line: nil))
    }

    @Test func aFlagAlwaysWins() {
        #expect(BoxPlan.wallChoice(requested: .mac, macOnly: xcode, fallback: .linux)
            == BoxWallChoice(wall: .mac, line: nil))
        #expect(BoxPlan.wallChoice(requested: .cage, macOnly: nil, fallback: .linux)
            == BoxWallChoice(wall: .cage, line: nil))
    }

    @Test func askingForLinuxOnAMacOnlyProjectWarnsOnce() {
        let choice = BoxPlan.wallChoice(requested: .linux, macOnly: xcode, fallback: .cage)
        #expect(choice.wall == .linux)
        #expect(choice.line
            == "  ◐ wall      linux box as asked, but this is an Xcode project (App.xcodeproj): Xcode and Apple SDKs won't run in it")
    }

    @Test func thePortsLineFlagsADatabase() {
        #expect(BoxPlan.cagePortsLine(ports: [5432, 3000])
            == "  ◐ local     the cage reaches 2 ports on this Mac: 5432 (PostgreSQL, database), 3000 · --linux keeps them closed")
    }

    @Test func thePortsLineIsQuietWhenNothingListens() {
        #expect(BoxPlan.cagePortsLine(ports: []) == nil)
        #expect(BoxPlan.cagePortsLine(ports: nil) == nil)
        #expect(BoxPlan.cagePortsLine(ports: [5173]) == "  ✓ local     the cage reaches 1 port on this Mac: 5173")
    }

    /// 7.3: the cage says it sits over the project folder, under the
    /// network line and before the ready line.
    @Test func theCageLinesSitUnderTheNetworkLine() throws {
        let launch = BoxLaunch(
            wall: .cage, project: "/Users/u/p", executable: "/bin/zsh", arguments: [],
            hook: nil, profile: nil, keys: .placeholders(["ANTHROPIC_API_KEY"]))
        let text = BoxPlan.launchedLines(
            launch, seconds: 0.4, home: "/Users/u", workingDirectory: "/Users/u/p",
            wallLines: BoxPlan.cageLines(ports: [9229]))
        let lines = text.split(separator: "\n").map(String.init)
        let network = try #require(lines.firstIndex { $0.contains("network") })
        #expect(lines[network + 1].contains("the box sits over your project folder"))
        #expect(lines[network + 2].contains("9229 (Node inspector, debugger)"))
        #expect(lines[network + 3].hasPrefix("  ready in"))
    }

    @Test func otherWallsPrintNoCageLines() {
        let launch = BoxLaunch(
            wall: .linux, project: "/Users/u/p", executable: "/bin/sh", arguments: [],
            hook: nil, profile: nil, keys: .none(next: "rv keys add"))
        let text = BoxPlan.launchedLines(launch, seconds: 1, home: "/Users/u", workingDirectory: "/Users/u/p")
        #expect(text.contains("sits over") == false)
    }
}
