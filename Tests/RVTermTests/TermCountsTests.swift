import Foundation
import RVHistory
import Testing
@testable import RVTerm

/// One tally (agreed 20 Dec): Glance, its strip, Stream and the run page
/// show the same numbers, labelled by window, and a stop at a box's edge
/// counts as stopped.
@Suite("rv term counts")
struct TermCountsTests {
    static let now = TermScreenTests.now
    static let calendar = TermScreenTests.calendar

    @Test func everyScreenShowsTheSameStops() throws {
        var state = TermStepsTests.liveRun()  // one key refused at the box's edge
        #expect(state.today.stopped == 1)
        #expect(state.lastHalfHour.stopped == 1)
        let glance = TermRunTests.text(state, width: 132, height: 34)
        #expect(glance.contains { $0.hasPrefix("   Today   ") && $0.contains("✕ 1 stopped") })
        #expect(glance.contains { $0.contains("Last 30 minutes") && $0.hasSuffix("✕ 1") })
        #expect(glance.contains { $0.contains("● pi") && $0.trimmingCharacters(in: .whitespaces).hasSuffix("✕ 1") })
        state.navigation.open(.stream)
        let stream = TermRunTests.text(state, width: 132, height: 34)
        #expect(stream[2].hasPrefix("   Today   ") && stream[2].contains("✕ 1 stopped"))
        state.navigation.open(.glance)
        state.open(run: TermRunID.short(TermRunTests.runtime))
        let page = TermRunTests.text(state, width: 132, height: 34)
        #expect(page.contains { $0.contains("·  ✕ 1 stopped  ·") })
    }

    /// rv status counts only this Mac's commands; the tally says which of
    /// its stops were at a box's edge so the two can be squared.
    @Test func stopsAtABoxsEdgeAreSaidSo() {
        let state = TermStepsTests.liveRun()
        #expect(state.today.atEdge == 1)
        let glance = TermRunTests.text(state, width: 132, height: 34)
        #expect(glance.contains { $0.contains("✕ 1 stopped (at a box's edge)") })
    }

    /// At 80 columns the tally takes shorter words, never a cut one.
    @Test func theTallyFitsAt80Columns() {
        let counts = TermCounts(commands: 1_204, stopped: 26, wouldStop: 9, copied: 21, atEdge: 26)
        let full = TermScreen.length(counts.spans(fitting: 200))
        #expect(full > 70)
        let fitted = counts.spans(fitting: 80 - 6 - TermScreen.todayLabel.count)
        let text = fitted.map(\.text).joined()
        // Still says the stops were at a box's edge.
        #expect(text == "1,204 cmds · ✕ 26 stopped (box edge) · ◐ 9 · ↶ 21")
        // In observe mode (nothing copied) ◐ keeps its words.
        let observing = TermCounts(commands: 1_204, stopped: 26, wouldStop: 9, atEdge: 26)
        #expect(observing.spans(fitting: 66).map(\.text).joined() == "1,204 cmds · ✕ 26 stopped (box edge) · ◐ 9 would stop")
        #expect(!text.contains("…"))
    }

    /// A key refused at the box's edge has nothing to "run yourself".
    @Test func aRefusedKeysCardSaysItStoppedAtTheEdge() throws {
        var state = TermStepsTests.liveRun()
        state.navigation.open(.stream)
        let row = try #require(state.streamRows.first { $0.event == .stopped && $0.run != nil })
        state.selectedRowID = row.id
        let lines = TermRunTests.text(state, width: 132, height: 34)
        #expect(lines.contains { $0.contains("rv stopped it at the edge of the box") })
        #expect(!lines.contains { $0.contains("run it yourself") })
    }

    /// rv doctor's speed probe and proof calls are rv checking itself.
    @Test func rvsOwnChecksStayOutOfStream() {
        var state = TermState(now: Self.now, mode: .guarding, calendar: Self.calendar)
        var probe = TermScreenTests.decision(-5, "echo rv-doctor-speed-check")
        probe.session = "rv-doctor"
        var proof = TermScreenTests.decision(-4, "git reset --hard", .denied, rule: "core.git:reset-hard")
        proof.session = "rv-proof-1234"
        state.absorb(decisions: Array(repeating: probe, count: 20) + [proof, TermScreenTests.decision(-3, "swift build")],
                     now: Self.now, calendar: Self.calendar)
        #expect(state.rows.map(\.text) == ["swift build"])
        #expect(state.today.commands == 1)
    }

    /// Narrow, Stream keeps the reason and drops the folder.
    @Test func narrowStreamKeepsTheReason() {
        var state = TermScreenTests.watchingDay()
        state.navigation.open(.stream)
        let lines = TermScreenTests.text(state)
        #expect(lines.contains { $0.contains("git reset --hard HEAD~3") && $0.contains("rewriting git history") })
    }

    /// At 80 columns Stream's tally keeps its words, like Glance's.
    @Test func narrowStreamTallyKeepsItsWords() {
        var state = TermScreenTests.watchingDay()
        let glance = TermScreenTests.text(state)
        state.navigation.open(.stream)
        let stream = TermScreenTests.text(state)
        #expect(stream[2] == "   Today   3 commands  ·  ✕ 0 stopped  ·  ◐ 1 would stop")
        #expect(glance.contains { $0 == stream[2] })
    }

    /// A running run's page names the turn it is on, as its card does.
    @Test func aLiveRunPageShowsTheCurrentPrompt() {
        var state = TermStepsTests.liveRun()
        state.open(run: TermRunID.short(TermRunTests.runtime))
        let page = TermRunTests.text(state, width: 132, height: 34)
        #expect(page[4].contains("\u{201C}now wire it to the API\u{201D}"))
    }

    /// Stream's reason and the opened card say the same words when the
    /// card's fit the column.
    @Test func listAndCardAgree() {
        var state = TermState(now: Self.now, mode: .watching, calendar: Self.calendar)
        state.absorb(decisions: [TermScreenTests.decision(-3, "cp a ~/elsewhere", rule: "builtin.action:out-of-repo-write")],
                     now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [TermScreenTests.observed(-3, "builtin.action:out-of-repo-write")], now: Self.now, calendar: Self.calendar)
        state.describeStops { _ in TermStopCard(headline: "writes outside this project", you: "x") }
        state.navigation.open(.stream)
        for width in [80, 132] {
            let lines = TermScreenTests.text(state, width: width, height: 24)
            #expect(lines.filter { $0.contains("writes outside this project") }.count == 2)
        }
    }

    /// A long reason ends at a word, never mid-word.
    @Test func reasonsAreCutAtAWord() {
        #expect(TermScreen.fitWords("a path rv could not resolve", 22) == "a path rv could not…")
        #expect(TermScreen.fitWords("short", 22) == "short")
    }

    /// A key the box asked for that rv doesn't hold, in words.
    @Test func anUnknownKeyReadsAsWords() {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [TermRunTests.event(-2, .secretUse, "unknown", decision: .denied)], now: Self.now, calendar: Self.calendar)
        state.navigation.open(.stream)
        #expect(state.streamRows.contains { $0.text == "asked for a key rv doesn't hold" })
        #expect(!state.streamRows.contains { $0.text.contains("key a key") })
    }

    @Test func underGuardAWouldAskRanWithACopy() {
        var state = TermState(now: Self.now, mode: .guarding, calendar: Self.calendar)
        state.absorb(decisions: [TermScreenTests.decision(-3, "rm -rf build")], now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [AuditEvent(time: Self.now.addingTimeInterval(-3), kind: .commandObserved, decision: .allowed,
                                        subject: "core.filesystem:rm-rf", agent: "claude", source: "hook",
                                        detail: ["would_be": "ask"])],
                     now: Self.now, calendar: Self.calendar)
        #expect(state.today.copied == 1)
        #expect(state.today.wouldStop == 0)
        let glance = TermScreenTests.text(state)
        #expect(glance.contains { $0.contains("↶ rv kept a copy, then let claude run it.") })
        #expect(glance.contains { $0.contains("↶ 1 ran with a copy") })
        #expect(!glance.contains { $0.contains("◐") })
        state.navigation.open(.stream)
        let stream = TermScreenTests.text(state, width: 132, height: 24)
        #expect(stream.contains { $0.contains("↶  claude") && $0.contains("rm -rf build") && $0.contains("ran with a copy") })
    }

    @Test func observeModeCountsWouldStopsNotCopies() {
        let state = TermScreenTests.watchingDay()
        #expect(state.today == TermCounts(commands: 3, stopped: 0, wouldStop: 1, copied: 0))
        #expect(state.lastHalfHour.wouldStop == 1)
    }

    @Test(arguments: [
        "core.git:reset-hard", "rv.indeterminate/selfProtection", "builtin.action:out-of-repo-write",
        "core.cloud:cloudCliDelete", "rv.indeterminate/inlineProgramNeedsJudge", "core.secrets:read-env-file",
    ])
    func reasonsAreWordsNeverIds(rule: String) {
        let row = TermRow(time: Self.now, event: .stopped, agent: "claude", text: "x", cwd: "/Users/chris/src/rv", rule: rule)
        let words = TermReasons.words(for: row)
        let id = String(rule.split(whereSeparator: { $0 == ":" || $0 == "/" }).last ?? "")
        #expect(!words.isEmpty && !words.contains(":") && !words.contains(id) && !words.contains("rv.indeterminate"))
    }
}

/// A failed sign-in at rv's proxy (20 Dec: Chris's "why is GitHub not
/// working?") is not a stop, and a line with no box id is not guessed
/// onto a box.
@Suite("rv term proxy failures")
struct TermProxyFailureTests {
    static func denial(_ reason: String) -> AuditEvent {
        AuditEvent(time: TermRunTests.now.addingTimeInterval(-10), kind: .egressDenied, decision: .denied,
                   subject: "github.com:443", reason: reason, source: "egress-denials.jsonl")
    }

    /// git's first, login-less request on every fetch: not shown at all.
    @Test func gitsLoginHandshakeIsNotShown() {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [Self.denial("denied-credential")], now: TermRunTests.now, calendar: TermRunTests.calendar)
        #expect(state.today.stopped == 0)
        #expect(!state.streamRows.contains { $0.text.contains("github.com") })
    }

    /// Claude's box start fetches several plugin repos at once: five
    /// login-less refusals in one second, then the fetches work. Nothing
    /// shows, nothing counts.
    @Test func parallelFetchesAtBoxStartShowNothing() {
        var state = TermRunTests.busyRun()
        let first = Self.denial("denied-credential")
        let burst = (0..<5).map { index -> AuditEvent in
            var event = first
            event.time = first.time.addingTimeInterval(Double(index) * 0.2)
            return event
        }
        state.absorb(audit: burst, now: TermRunTests.now, calendar: TermRunTests.calendar)
        #expect(state.today.stopped == 0)
        #expect(!state.streamRows.contains { $0.text.contains("github.com") })
    }

    @Test func aFailedConnectionIsNotAStop() throws {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [Self.denial("dial-failed")], now: TermRunTests.now, calendar: TermRunTests.calendar)
        #expect(state.today.stopped == 0)
        // No box id: no run page claims it.
        #expect(!(state.runs.first?.lines.contains { $0.subject == "github.com:443" } ?? true))
        let row = try #require(state.streamRows.first { $0.text.contains("github.com") })
        #expect(row.text == "can't reach github.com")
        #expect(row.event == .ran && row.failed && row.agent == "a box")
        state.navigation.open(.stream)
        let lines = TermRunTests.text(state, width: 132, height: 30)
        #expect(lines.contains { $0.contains("can't reach github.com") && $0.contains("failed, not stopped") })
    }

    @Test func aPolicyDenialIsStillAStop() {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [Self.denial("denied-policy")], now: TermRunTests.now, calendar: TermRunTests.calendar)
        #expect(state.today.stopped == 1)
    }

    @Test func observeModeHasOneHeaderWord() {
        let lines = TermScreenTests.text(TermScreenTests.watchingDay())
        #expect(lines[0].hasSuffix("◐ rv observing   08:00"))
        #expect(!lines[0].contains("rv on"))
        #expect(TermScreenTests.text(TermRunTests.busyRun())[0].hasSuffix("● rv on   08:00"))
    }
}

/// 21 Dec, Chris: "what does 'asked for a key rv doesn't hold' mean?" The
/// line says where the request was going and why rv's key relay said no.
@Suite("rv term refused keys")
struct TermRefusedKeyTests {
    static func refused(_ subject: String, _ detail: [String: String]) -> AuditEvent {
        TermRunTests.event(-5, .secretUse, subject, decision: .denied, source: "secret-gateway", detail: detail)
    }

    @Test func anUnknownStandInNamesTheSiteAndWhy() throws {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [Self.refused("unknown", ["refusal": "unknownPlaceholder", "method": "POST",
                                                      "path": "/v1/messages", "upstream": "api.anthropic.com"])],
                     now: TermRunTests.now, calendar: TermRunTests.calendar)
        let line = try #require(state.runs.first?.lines.first { $0.verdict == .stopped })
        let words = TermRunScreen.edgeWords(line)
        #expect(words.text == "asked for a key rv doesn't hold for api.anthropic.com")
        #expect(words.detail == "not one of your keys")
    }

    /// Chris's row: an unreadable connection on the relay's port as keys
    /// were staged (refusal malformed, method and path "?"). No key was
    /// asked for: it isn't shown or counted.
    @Test func aConnectionCheckIsNotAKeyRequest() {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [Self.refused("unknown", ["refusal": "malformed", "method": "?", "path": "?", "status": "400"])],
                     now: TermRunTests.now, calendar: TermRunTests.calendar)
        #expect(state.runs.first?.stops == 0)
        #expect(state.today.stopped == 0)
        #expect(!(state.runs.first?.lines.contains { $0.subject == TermWall.unknownKey } ?? true))
    }

    @Test func withoutASiteItNamesTheCall() throws {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [Self.refused("unknown", ["refusal": "noPlaceholder", "method": "POST", "path": "/v1/messages"])],
                     now: TermRunTests.now, calendar: TermRunTests.calendar)
        let line = try #require(state.runs.first?.lines.first { $0.verdict == .stopped })
        #expect(TermRunScreen.edgeWords(line) == ("asked for a key rv doesn't hold for POST /v1/messages", "no key in the request"))
    }

    @Test func aKnownKeyNamesItself() throws {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [Self.refused("OPENROUTER_API_KEY", ["refusal": "outsideAllowRules", "upstream": "openrouter.ai"])],
                     now: TermRunTests.now, calendar: TermRunTests.calendar)
        let line = try #require(state.runs.first?.lines.first { $0.verdict == .stopped })
        #expect(TermRunScreen.edgeWords(line) == ("tried to use OPENROUTER_API_KEY for openrouter.ai", "outside what the key may call"))
    }
}

/// 21 Dec, build 26: a run whose box Chris had closed still offered to
/// land its files.
@Suite("rv term closed boxes")
struct TermClosedBoxTests {
    @Test func aClosedBoxsRunDoesNotOfferToLand() throws {
        var state = TermGlanceTests.withStranded()
        let site = try #require(state.runs.first { $0.id == "0b3c9" })
        #expect(site.facts.stranded)
        let workspace = try #require(site.facts.workspace)
        state.absorb(audit: [AuditEvent(time: TermRunTests.now.addingTimeInterval(-60), kind: .workspace("closed"),
                                        decision: .info, subject: "/Users/chris/code/site", workspace: workspace.uppercased(),
                                        source: "workspace-lifecycle.jsonl")],
                     now: TermRunTests.now, calendar: TermRunTests.calendar)
        let closed = try #require(state.runs.first { $0.id == "0b3c9" })
        #expect(!closed.facts.stranded)
        state.open(run: "0b3c9")
        let page = TermRunTests.text(state, width: 132, height: 30)
        #expect(!page.contains { $0.contains("didn't finish") || $0.contains("h lands") || $0.contains("land its files") })
        #expect(page.contains { $0.contains("nothing stopped") })
        #expect(!page.contains { $0.contains("✕ 0") })
    }
}
