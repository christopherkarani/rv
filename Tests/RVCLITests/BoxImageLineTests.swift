import Foundation
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI

/// What `rv claude` says while the agent image downloads (B7-B10), and the
/// rv-own words it takes before the agent's (B27).
@Suite("box image line")
struct BoxImageLineTests {
    static let ink = Ink(colorOffPalette)

    @Test func theSpinnerSaysHowFarHowFastAndHowLong() {
        var progress = BoxImageProgress()
        #expect(progress.spinnerText == "Checking the box's files")
        progress.take(.downloading(.image, done: 300_000_000, total: 1_010_000_000), at: 0)
        #expect(progress.spinnerText == "Getting the agent image  300 of 1,010 MB")
        progress.take(.downloading(.image, done: 312_000_000, total: 1_010_000_000), at: 4)
        #expect(progress.spinnerText == "Getting the agent image  312 of 1,010 MB · 3.0 MB/s · about 4 min left")
    }

    @Test func aDroppedConnectionSaysItIsTryingAgain() {
        var progress = BoxImageProgress()
        progress.take(.downloading(.image, done: 600_000_000, total: 1_010_000_000), at: 0)
        progress.take(.retrying(.image, attempt: 2, limit: 8, done: 656_000_000, total: 1_010_000_000), at: 3)
        #expect(progress.spinnerText
            == "Getting the agent image  656 of 1,010 MB · the connection dropped, trying again (2 of 8)")
        progress.take(.unpacking(.image), at: 300)
        #expect(progress.spinnerText == "Unpacking the agent image")
    }

    @Test func asecondLaunchWaitsForTheFirstsDownload() {
        var progress = BoxImageProgress()
        progress.take(.waiting, at: 0)
        #expect(progress.spinnerText == "Another rv is getting the agent image · waiting for it")
        #expect(progress.doneLine(seconds: 1, ink: Self.ink) == "✓ Image     agent image, ready [1.0s]")
    }

    @Test func theDoneLineOnlyFollowsADownload() {
        var progress = BoxImageProgress()
        #expect(progress.doneLine(seconds: 0.2, ink: Self.ink) == nil)
        progress.take(.downloading(.image, done: 1_010_000_000, total: 1_010_000_000), at: 0)
        let line = progress.doneLine(seconds: 341, ink: Self.ink)
        #expect(line?.hasPrefix("✓ Image     agent image 1.0 GB, downloaded once [") == true)
    }

    @Test func aStoppedDownloadSaysWhatIsKeptAndHowToGoOn() {
        var progress = BoxImageProgress()
        progress.take(.downloading(.image, done: 656_000_000, total: 1_010_000_000), at: 0)
        let refusal = progress.refusal(.network, again: "rv claude")
        #expect(refusal.why == "The download of the agent image stopped at 656 of 1,010 MB (the connection dropped).")
        #expect(refusal.fix == "what arrived is kept, so it picks up from there: rv claude")
        // Never the helper's own words.
        #expect(refusal.text.contains("NIO") == false)
        #expect(refusal.text.contains("rv-microvm") == false)
    }

    @Test func numbersReadAsPeopleSayThem() {
        #expect(BoxImageWords.amount(done: 640_000, total: 900_000) == "640 of 900 KB")
        #expect(BoxImageWords.amount(done: 312_000_000, total: 0) == "312 MB")
        #expect(BoxImageWords.size(1_010_000_000) == "1.0 GB")
        #expect(BoxImageWords.size(656_000_000) == "656 MB")
        #expect(BoxImageWords.speed(1_200_000) == "1.2 MB/s")
        #expect(BoxImageWords.speed(840_000) == "840 KB/s")
        #expect(BoxImageWords.timeLeft(30) == "less than a minute left")
        #expect(BoxImageWords.timeLeft(540) == "about 9 min left")
        #expect(BoxImageWords.timeLeft(100_000) == nil)
        #expect(BoxImageWords.grouped(1_010) == "1,010")
        #expect(BoxImageWords.grouped(1_234_567) == "1,234,567")
    }

    @Test func rvTakesItsOwnWordsBeforeTheAgents() {
        #expect(BoxAgentFlags.take(["--linux"]) == .init(linux: true))
        #expect(BoxAgentFlags.take(["--verbose", "--profile", "work", "-p", "fix it"])
            == .init(verbose: true, profile: "work", rest: ["-p", "fix it"]))
        #expect(BoxAgentFlags.take(["--profile=work", "--resume"]) == .init(profile: "work", rest: ["--resume"]))
        // After the agent's first word, or after --, everything is the agent's.
        #expect(BoxAgentFlags.take(["--resume", "--linux"]) == .init(rest: ["--resume", "--linux"]))
        #expect(BoxAgentFlags.take(["--", "--linux"]) == .init(rest: ["--linux"]))
        #expect(BoxAgentFlags.take([]) == .init())
    }

    @Test func rvsLinesAfterTheAgentStartAtTheLeftEdge() {
        #expect(BoxFreshLine.text(columns: 4) == "    \r\u{1B}[K")
        #expect(BoxFreshLine.text(columns: 0) == "\n")
    }

    @Test func theInterruptedStartSaysWhatIsKept() {
        var progress = BoxImageProgress()
        progress.take(.downloading(.image, done: 312_000_000, total: 1_010_000_000), at: 0)
        let refusal = BoxImageAgain.interrupted(progress, again: "rv claude")
        #expect(refusal.why == "Stopped. Nothing started.")
        #expect(refusal.fix == "the download keeps its 312 of 1,010 MB; pick it up: rv claude")
        #expect(refusal.exitCode == 130)
        #expect(BoxImageAgain.interrupted(nil, again: "rv claude").fix == "start it again: rv claude")
    }
}
