import Testing
import RVTheme

/// What the terminal can do beyond colour (the bold look, 2026-12-20):
/// detection reads variables only, and anything not detected stays off.
struct TerminalPowersTests {
    private static func powers(_ environment: [String: String], terminal: Bool = true, quiet: Bool = false) -> TerminalPowers {
        TerminalPowers(environment: environment, isTerminal: terminal, quiet: quiet)
    }

    private static let all = TerminalPowers(links: true, progress: true, title: true, notify: .osc777)

    // MARK: Detection

    @Test func aPipeCIAnAgentOrAnOptOutHasNoPowers() {
        let ghostty = ["TERM_PROGRAM": "ghostty", "TERM": "xterm-ghostty"]
        #expect(Self.powers(ghostty) != .none)
        #expect(Self.powers(ghostty, terminal: false) == .none)
        #expect(Self.powers(ghostty, quiet: true) == .none)
        #expect(Self.powers(ghostty.merging(["RV_TERMINAL_POWERS": "0"]) { $1 }) == .none)
        #expect(Self.powers(ghostty.merging(["RV_TERMINAL_POWERS": "1"]) { $1 }) != .none)
        #expect(Self.powers(["TERM_PROGRAM": "ghostty", "TERM": "dumb"]) == .none)
        #expect(Self.powers(["TERM_PROGRAM": "ghostty", "TERM": "DUMB"]) == .none)
    }

    @Test func tmuxAndScreenSwallowOSCSoStayOff() {
        #expect(Self.powers(["TERM_PROGRAM": "ghostty", "TMUX": "/tmp/tmux-501/default,1,0"]) == .none)
        #expect(Self.powers(["TERM_PROGRAM": "WezTerm", "TERM": "screen-256color"]) == .none)
    }

    @Test func eachKnownTerminalGetsItsOwnPowers() {
        #expect(Self.powers(["TERM_PROGRAM": "ghostty"])
            == TerminalPowers(links: true, progress: true, title: true, notify: .osc777))
        #expect(Self.powers(["TERM_PROGRAM": "WezTerm"])
            == TerminalPowers(links: true, progress: true, title: true, notify: .osc9))
        #expect(Self.powers(["TERM_PROGRAM": "vscode"])
            == TerminalPowers(links: true, progress: false, title: false, notify: .none))
        #expect(Self.powers(["TERM": "xterm-kitty"])
            == TerminalPowers(links: true, progress: false, title: true, notify: .osc777))
        #expect(Self.powers(["WT_SESSION": "c0ffee"])
            == TerminalPowers(links: true, progress: true, title: true, notify: .none))
        #expect(Self.powers(["TERM_PROGRAM": "Apple_Terminal"]) == TerminalPowers(title: true))
        #expect(Self.powers(["TERM_PROGRAM": "Hyper", "TERM": "xterm-256color"]) == .none)
        #expect(Self.powers([:]) == .none)
    }

    @Test func iTerm2DrawsProgressFrom3Point6() {
        func iterm(_ version: String?) -> TerminalPowers {
            var environment = ["TERM_PROGRAM": "iTerm.app"]
            environment["TERM_PROGRAM_VERSION"] = version
            return Self.powers(environment)
        }
        #expect(iterm("3.6.0") == TerminalPowers(links: true, progress: true, title: true, notify: .osc9))
        #expect(iterm("3.10.1").progress)
        #expect(iterm("4.0").progress)
        #expect(iterm("3.6beta2").progress)
        #expect(iterm("3.5.9").progress == false)
        #expect(iterm("2.9").progress == false)
        #expect(iterm(nil).progress == false)
        #expect(iterm(nil).links)
        #expect(iterm(nil).notify == .osc9)
    }

    // MARK: Sequences

    @Test func progressIsOSC9Point4ClampedToWholePercents() {
        #expect(Self.all.progressSequence(nil) == "\u{1B}]9;4;0;0\u{07}")
        #expect(Self.all.progressSequence(0) == "\u{1B}]9;4;1;0\u{07}")
        #expect(Self.all.progressSequence(0.426) == "\u{1B}]9;4;1;43\u{07}")
        #expect(Self.all.progressSequence(1.5) == "\u{1B}]9;4;1;100\u{07}")
        #expect(Self.all.progressSequence(-1) == "\u{1B}]9;4;1;0\u{07}")
        #expect(Self.all.progressFailed() == "\u{1B}]9;4;2;100\u{07}")
    }

    @Test func titleAndNotifyNeverCarryControlCharactersOrSemicolons() {
        #expect(Self.all.titleSequence("rv; setup\u{07}\u{1B}x") == "\u{1B}]2;rv setupx\u{07}")
        #expect(Self.all.notifySequence(title: "rv", body: "done; 3 steps\n")
            == "\u{1B}]777;notify;rv;done 3 steps\u{07}")
        let iterm = TerminalPowers(notify: .osc9)
        #expect(iterm.notifySequence(title: "rv", body: "done; 3 steps") == "\u{1B}]9;rv: done 3 steps\u{07}")
    }

    @Test func aPowerThatIsOffWritesNothing() {
        let none = TerminalPowers.none
        #expect(none.progressSequence(nil).isEmpty)
        #expect(none.progressSequence(0.5).isEmpty)
        #expect(none.progressFailed().isEmpty)
        #expect(none.titleSequence("rv").isEmpty)
        #expect(none.notifySequence(title: "rv", body: "done").isEmpty)
        let linksOnly = TerminalPowers(links: true)
        #expect(linksOnly.progressSequence(0.5).isEmpty)
        #expect(linksOnly.titleSequence("rv").isEmpty)
    }
}
