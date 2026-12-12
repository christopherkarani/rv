import Foundation
import RVHistory
import Testing
@testable import RVTerm

/// J3: `a` and `d` on Needs you, the G gate, and the frames at 80×24 and
/// 240×70. The reducer only names a request; it never answers one.
@Suite("rv term answers")
struct TermAnswersTests {
    static let now = TermScreenTests.now
    static let calendar = TermScreenTests.calendar

    static func proposal(_ id: String = "p-21", since: TimeInterval = -120) -> TermAsk {
        TermAsk(
            id: "proposal:\(id)", agent: "claude", summary: "asks that safety goes from strict to normal",
            since: now.addingTimeInterval(since), kind: "Proposal",
            detail: "\u{201C}the strict pack blocks my migration\u{201D} · in ~/src/rv", allowLabel: "Approve",
            allow: .run("rv proposals approve \(id)"), deny: .run("rv proposals reject \(id)"), check: "Touch ID")
    }

    static let hostAsk = TermAsk(
        id: "pending:1", agent: "codex", summary: "asks for: shared branch mutation", since: now.addingTimeInterval(-30),
        detail: "in rv", allow: .tell("Answer codex where it asked"), deny: .tell("Answer codex where it asked"))

    static let unlock = TermAsk(
        id: "unlock:abc", agent: "claude", summary: "asks to run git push --force origin main",
        since: now.addingTimeInterval(-10), kind: "Allow once", detail: "in ~/code/app",
        allow: .tell("Type the code from claude's stop", command: "rv unlock <code>"),
        deny: .leave("Left stopped: claude can't run it"))

    static func state(_ asks: [TermAsk], view: TermView = .glance, canAnswer: Bool = true) -> TermState {
        var state = TermState(now: now, mode: .watching, start: view, calendar: calendar)
        state.asks = asks
        state.canAnswer = canAnswer
        return state
    }

    static func text(_ state: TermState, width: Int = 80, height: Int = 24) -> [String] {
        TermScreenTests.text(state, width: width, height: height)
    }

    // MARK: - The reducer

    @Test func allowOnAProposalNamesItsCommandOnce() {
        var state = Self.state([Self.proposal()])
        state.press(.allow, width: 80)
        let named = state.takeRequest()
        #expect(named == TermRequest(askID: "proposal:p-21", decision: .allow, command: "rv proposals approve p-21"))
        let again = state.takeRequest()
        #expect(again == nil)
        #expect(state.waiting.count == 1, "naming a request answers nothing")
    }

    @Test func denyNamesTheRejectCommand() {
        var state = Self.state([Self.proposal()], view: .needsYou)
        state.press(.deny, width: 80)
        let next = state.takeRequest()
        #expect(next?.command == "rv proposals reject p-21")
    }

    @Test func aDoneRequestLeavesWithATick() throws {
        var state = Self.state([Self.proposal()])
        state.press(.allow, width: 80)
        let taken = state.takeRequest()
        let request = try #require(taken)
        state.finish(request, ok: true, line: "Approved p-21")
        #expect(state.waiting.isEmpty)
        let lines = Self.text(state)
        #expect(lines.contains { $0.contains("✓ Approved p-21.") })
        #expect(lines.contains { $0.contains("back to work") })
        state.tick(Self.now.addingTimeInterval(5))
        #expect(Self.text(state).contains { $0.contains("Nothing needs you.") })
    }

    @Test func aRefusedRequestKeepsItsCard() throws {
        var state = Self.state([Self.proposal()], view: .needsYou)
        state.press(.allow, width: 80)
        let taken = state.takeRequest()
        let request = try #require(taken)
        state.finish(request, ok: false, line: "p-21 was not approved; nothing changed")
        #expect(state.waiting.count == 1)
        let lines = Self.text(state)
        print(lines.joined(separator: "\n"))
        #expect(lines.contains { $0.contains("✕ p-21 was not approved; nothing changed") })
        #expect(lines.contains { $0.contains("a  Approve      d  Deny") })
    }

    @Test func withoutTheOwnerAtTheTerminalTheKeyShowsTheCommand() {
        var state = Self.state([Self.proposal()], canAnswer: false)
        state.press(.allow, width: 80)
        let next = state.takeRequest()
        #expect(next == nil)
        let lines = Self.text(state)
        #expect(lines.contains { $0.contains("Answer this at your own terminal.") })
        #expect(lines.contains { $0.trimmingCharacters(in: .whitespaces) == "→ rv proposals approve p-21" })
        state.tick(Self.now.addingTimeInterval(10))
        #expect(state.message != nil, "a command to type stays up long enough to copy")
        state.tick(Self.now.addingTimeInterval(16))
        #expect(state.message == nil)
    }

    @Test func aHostAskIsAnsweredWhereItAsked() {
        var state = Self.state([Self.hostAsk])
        state.press(.allow, width: 80)
        let next = state.takeRequest()
        #expect(next == nil)
        #expect(Self.text(state).contains { $0.contains("Answer codex where it asked.") })
        #expect(state.waiting.count == 1)
    }

    @Test func anUnlockShowsTheCodeToTypeAndDenyLeavesItStopped() {
        var state = Self.state([Self.unlock])
        state.press(.allow, width: 80)
        let next = state.takeRequest()
        #expect(next == nil)
        #expect(Self.text(state).contains { $0.contains("→ rv unlock <code>") })
        state.press(.deny, width: 80)
        let afterDeny = state.takeRequest()
        #expect(afterDeny == nil)
        #expect(state.waiting.isEmpty)
        #expect(Self.text(state).contains { $0.contains("Left stopped: claude can't run it.") })
    }

    @Test func theKeysAnswerTheOldestRequestFirst() {
        var state = Self.state([Self.unlock, Self.proposal(since: -600), Self.hostAsk])
        #expect(state.waiting.map(\.id) == ["proposal:p-21", "pending:1", "unlock:abc"])
        state.press(.allow, width: 80)
        let next = state.takeRequest()
        #expect(next?.askID == "proposal:p-21")
    }

    @Test func streamKeepsAAndDToItself() {
        var state = Self.state([Self.proposal()], view: .stream)
        state.press(.allow, width: 80)
        state.press(.deny, width: 80)
        let next = state.takeRequest()
        #expect(next == nil)
        #expect(state.message == nil)
    }

    // MARK: - Start guarding

    @Test func whileTheJudgeIsInShadowNothingOffersGuarding() {
        var state = TermScreenTests.watchingDay()
        #expect(state.guardOffer == .closed)
        let lines = Self.text(state)
        #expect(!lines.contains { $0.contains("Ready to guard") })
        #expect(!lines.contains { $0.contains("start guarding") })
        #expect(lines[23].contains("space stream   3 needs you   ctrl-k everything   ? keys"))
        state.press(.keys, width: 80)
        #expect(Self.text(state).contains { $0.contains("G         start guarding (comes next)") })
        state.press(.quit, width: 80)
        state.press(.startGuarding, width: 80)
        #expect(Self.text(state).contains { $0.contains("Starting guarding from rv term comes next.") })
        #expect(state.mode == .watching)
    }

    @Test func aLiveJudgeShowsTheCardButGStillComesNext() {
        var state = TermScreenTests.watchingDay()
        state.guardOffer = .comesNext
        #expect(Self.text(state).contains { $0.contains("◐ Ready to guard") })
        state.press(.startGuarding, width: 80)
        #expect(state.mode == .watching)
        let next = state.takeRequest()
        #expect(next == nil)
    }

    // MARK: - Frames

    @Test(arguments: [(80, 24), (240, 70)])
    func everyViewFitsWithARequestWaiting(width: Int, height: Int) {
        for view in TermView.allCases {
            var state = TermScreenTests.watchingDay()
            state.asks = [Self.proposal(), Self.hostAsk]
            state.canAnswer = true
            state.navigation.open(view)
            let lines = Self.text(state, width: width, height: height)
            if view != .glance || width == 240 { print(lines.joined(separator: "\n")) }
            #expect(lines.count == height)
            #expect(lines.allSatisfy { $0.count <= width })
            #expect(lines[0].contains("Needs you 2"))
            switch view {
            case .glance, .needsYou:
                #expect(lines.contains { $0.contains("PROPOSAL   1 of 2") })
                #expect(lines.contains { $0.contains("⏺ claude asks that safety goes from strict to normal") })
                #expect(lines.contains { $0.contains("a  Approve      d  Deny") && $0.contains("Touch ID") })
                #expect(lines[height - 1].contains("a allow   d deny"))
            case .stream:
                #expect(lines.contains { $0.contains("git reset --hard HEAD~3") })
                if width == 240 {
                    #expect(lines[2].hasPrefix("  Agents"))
                    #expect(lines.contains { $0.contains("Why it ran") || $0.contains("Guarding would") })
                }
            }
        }
    }

    @Test func theWhySheetOpensFromANarrowStream() {
        var state = TermScreenTests.watchingDay()
        state.navigation.open(.stream)
        state.press(.down, width: 80)
        state.press(.enter, width: 80)
        let lines = Self.text(state)
        #expect(lines.contains { $0.contains("◐  Would stop") })
        #expect(lines.contains { $0.contains("core.git:reset-hard") })
        #expect(lines.contains { $0.contains("esc close") })
        state.press(.navigation(.escape), width: 80)
        #expect(state.sheet == nil)
    }
}
