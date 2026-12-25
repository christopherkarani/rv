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

    @Test func theImageRowSaysHowFarHowFastAndHowLong() {
        var progress = BoxImageProgress()
        #expect(progress.row == InkLiveRow("checking the agent image"))
        progress.take(.layers(done: 9, total: 15), at: 0)
        progress.take(.downloading(.image, done: 300_000_000, total: 1_010_000_000), at: 0)
        #expect(progress.row == InkLiveRow(
            "300 of 1,010 MB", bar: .init(done: 300_000_000, total: 1_010_000_000), under: "layer 10 of 15"))
        progress.take(.downloading(.image, done: 312_000_000, total: 1_010_000_000), at: 4)
        #expect(progress.row.right == "3.0 MB/s")
        #expect(progress.row.under == "layer 10 of 15 · about 4 min left")
        progress.take(.layers(done: 10, total: 15), at: 5)
        #expect(progress.row.under?.hasPrefix("layer 11 of 15") == true)
    }

    @Test func aDroppedConnectionSaysItIsReconnecting() {
        var progress = BoxImageProgress()
        progress.take(.downloading(.image, done: 600_000_000, total: 1_010_000_000), at: 0)
        progress.take(.retrying(.image, attempt: 2, limit: 8, done: 656_000_000, total: 1_010_000_000), at: 3)
        #expect(progress.row.right == "reconnecting · 2 of 8")
        #expect(progress.row.rightWarns)
        progress.take(.layers(done: 15, total: 15), at: 299)
        progress.take(.unpacking(.image), at: 300)
        #expect(progress.row == InkLiveRow("unpacking", bar: .init(done: 1, total: 1, shimmers: false), right: "15 layers"))
        #expect(progress.doneDetail == "agent image 1.0 GB · downloaded once, unpacked")
    }

    @Test func asecondLaunchWaitsForTheFirstsDownload() {
        var progress = BoxImageProgress()
        progress.take(.waiting, at: 0)
        #expect(progress.row == InkLiveRow("waiting for another rv to get it"))
        #expect(progress.doneDetail == "agent image · another rv got it")
    }

    @Test func theDoneLineOnlyFollowsADownload() {
        var progress = BoxImageProgress()
        #expect(progress.doneDetail == nil)
        progress.take(.downloading(.image, done: 1_010_000_000, total: 1_010_000_000), at: 0)
        #expect(progress.doneDetail == "agent image 1.0 GB · downloaded once")
    }

    @Test func aLongDownloadSaysOneTrueThingAtATime() {
        #expect(BoxImageWords.fact(agent: "claude", seconds: 5) == nil)
        #expect(BoxImageWords.fact(agent: "claude", seconds: 20, host: .mac)
            == "while you wait · Your real keys stay on this Mac; Claude gets stand-ins.")
        #expect(BoxImageWords.fact(agent: "claude", seconds: 27)?.contains("rv undo") == true)
        #expect(BoxImageWords.fact(agent: "claude", seconds: 20 + 6 * 4) == BoxImageWords.fact(agent: "claude", seconds: 20))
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
