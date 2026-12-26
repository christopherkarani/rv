import Testing
import RVTheme

/// The bold look (2026-12-20): ◆ rv, pill, header, bar, charts made of
/// text, links. Colour off each piece is plain words or nothing.
struct InkBoldTests {
    let plain = Ink(colorOffPalette)
    let color = Ink(Palette(for: ColorCapability(colorsEnabled: true)))
    let reset = "\u{1B}[0m"

    @Test func pillTurnsIntoWordsWithColourOff() {
        #expect(color.pill(.stopped) == "\u{1B}[1;38;5;16;48;5;203m STOPPED " + reset)
        #expect(color.pill(.on) == "\u{1B}[1;38;5;16;48;5;78m ON " + reset)
        #expect(color.pill(.watching) == "\u{1B}[1;38;5;16;48;5;215m WATCHING " + reset)
        #expect(color.pill(.off) == "\u{1B}[1;7;2m OFF " + reset)
        for verdict in Verdict.allCases {
            #expect(plain.pill(verdict) == verdict.rawValue)
        }
    }

    /// The ◆ takes the state's colour and rv keeps its bold; colour off the
    /// same characters stay.
    @Test func theMarkTakesTheStatesColour() {
        #expect(color.title("why") == "\u{1B}[1m◆" + reset + " \u{1B}[1mrv why" + reset)
        #expect(color.brand(.stopped) == color.bad("◆"))
        #expect(color.brand(.on) == color.good("◆"))
        #expect(color.brand(.watching) == color.warn("◆"))
        #expect(color.brand(.observing) == color.warn("◆"))
        #expect(color.brand(.off) == color.name("◆"))
        #expect(plain.title("why", state: .stopped) == "◆ rv why")
        #expect(plain.title() == "◆ rv")
        // A pill colours it; without one, `state` does.
        #expect(color.header("doctor", pill: .on).hasPrefix(color.good("◆")))
        #expect(color.header("", state: .on) == color.title(state: .on))
    }

    @Test func headerColourOffIsOneLineOfFacts() {
        #expect(plain.header("why", pill: .stopped, right: "claude · 4m ago") == "◆ rv why · stopped · claude · 4m ago")
        #expect(plain.header("log", note: "", right: "") == "◆ rv log")
        #expect(plain.header("") == "◆ rv")
        #expect(plain.header("keys", note: "2 locked") == "◆ rv keys · 2 locked")
    }

    @Test func headerPushesItsContextToTheRightEdge() {
        let line = color.header("why", pill: .stopped, right: "claude · 4m ago", width: 80)
        #expect(line.hasPrefix(color.title("why", state: .stopped) + "  " + color.pill(.stopped)))
        #expect(line.hasSuffix(color.detail("claude · 4m ago")))
        #expect(Ink.visibleWidth(line) == 80)
        // Too narrow: two spaces still part the sides.
        let narrow = color.header("why", pill: .stopped, right: "claude · 4m ago", width: 10)
        #expect(Ink.visibleWidth(narrow) == 8 + 2 + 9 + 2 + 15)
        #expect(color.header("why") == color.title("why"))
    }

    @Test func aBarKeepsItsPlaceWithColourOff() {
        #expect(color.bar(.bad, "git reset --hard") == "\u{1B}[1;31m▌" + reset + " git reset --hard")
        #expect(color.bar(.plain, "x") == "▌ x")
        #expect(plain.bar(.bad, "git reset --hard") == "  git reset --hard")
    }

    @Test func sparkAndMeterAreColourOnly() {
        #expect(color.spark([0, 5, 10]) == color.detail("▁▅") + color.name("█"))
        #expect(color.spark([3]) == color.detail("") + color.name("█"))
        #expect(color.spark([]) == "")
        #expect(plain.spark([0, 5, 10]) == "")
        #expect(color.meter(0.5, width: 4) == color.command("▇▇") + color.detail("░░"))
        #expect(color.meter(-1, width: 3) == color.command("") + color.detail("░░░"))
        #expect(color.meter(0.5, width: 0) == "")
        #expect(plain.meter(0.5) == "")
    }

    @Test func changeIsGreenPlusAndRedMinus() {
        #expect(plain.change(added: 12, removed: 8) == "+12 −8")
        #expect(plain.change(added: 0, removed: 0) == "+0")
        #expect(plain.change(added: 0, removed: 3) == "−3")
        #expect(plain.change(added: 4, removed: 0) == "+4")
        #expect(color.change(added: 12, removed: 8) == color.good("+12") + " " + color.bad("−8"))
    }

    @Test func aLinkIsClickableOnlyWhereTheTerminalDrawsOne() {
        #expect(color.link("docs", url: "https://rv.dev/docs") == "docs")
        let linked = Ink(Palette(for: ColorCapability(colorsEnabled: true), hyperlinks: true))
        #expect(linked.link("docs", url: "https://rv.dev/docs") == "\u{1B}]8;;https://rv.dev/docs\u{1B}\\docs\u{1B}]8;;\u{1B}\\")
        // Controls and spaces never reach the URL.
        #expect(linked.link("docs", url: "https://rv.dev/\u{07}a b\u{1B}") == "\u{1B}]8;;https://rv.dev/ab\u{1B}\\docs\u{1B}]8;;\u{1B}\\")
        #expect(linked.link("docs", url: "") == "docs")
        // Colour off there are no links, whatever was asked.
        let off = Ink(Palette(for: ColorCapability(colorsEnabled: false), hyperlinks: true))
        #expect(off.link("docs", url: "https://rv.dev/docs") == "docs")
        #expect(Ink.visibleWidth(linked.link("docs", url: "https://rv.dev/docs")) == 4)
    }

    @Test func visibleWidthCountsOnlyWhatShows() {
        #expect(Ink.visibleWidth("✓ ok") == 4)
        #expect(Ink.visibleWidth(color.done + " ok") == 4)
        #expect(Ink.visibleWidth("\u{1B}]2;title\u{07}x") == 1)
        #expect(Ink.visibleWidth("a\tb") == 2)
        #expect(Ink.visibleWidth("") == 0)
    }

    @Test func timesShowOnlyForWorkOf100msOrMore() {
        #expect(plain.timingIfWorthIt(nil) == nil)
        #expect(plain.timingIfWorthIt(0) == nil)
        #expect(plain.timingIfWorthIt(0.0999) == nil)
        #expect(plain.timingIfWorthIt(0.1) == "[0.1s]")
        #expect(plain.timingIfWorthIt(14.2) == "[14s]")
        #expect(color.timingIfWorthIt(0.6) == color.detail("[0.6s]"))
        #expect(plain.doneLine("Read", seconds: 0.02) == "✓ Read")
        #expect(plain.doneLine("Read", seconds: 0.6) == "✓ Read [0.6s]")
    }

    @Test func marksKeepOneColourEach() {
        #expect(color.mark(.done) == color.good("✓"))
        #expect(color.mark(.live) == color.good("●"))
        #expect(color.mark(.stopped) == color.bad("✕"))
        #expect(color.mark(.watching) == color.warn("◐"))
        #expect(color.mark(.next) == color.detail(">"))
        #expect(color.mark(.rv) == color.name("◆"))
        for mark in Mark.allCases {
            #expect(plain.mark(mark) == mark.rawValue)
        }
    }

    @Test func theOldCyanHeadingAndBlueTraceAreGone() {
        let palette = Palette(for: ColorCapability(colorsEnabled: true))
        #expect(palette.heading == palette.fact)
        #expect(palette.trace == palette.command)
        let truecolor = Palette(for: ColorCapability(colorsEnabled: true), depth: .truecolor)
        #expect(truecolor.command == "\u{1B}[38;2;82;168;255m")
        #expect(truecolor.trace == truecolor.command)
    }
}

/// A `Screen` renders the same words for a pipe as for a terminal.
struct ScreenRenderTests {
    @Test func everyBlockColourOffIsPlainWords() {
        let screen = Screen([
            .header("why", pill: .stopped, right: "claude · 4m ago"),
            .gap,
            .result(.stopped, "Stops", detail: "throws away changes", seconds: 0.05),
            .result(.done, "Checked", seconds: 1.24),
            .rows([
                Screen.Row("Today", "3 stopped"),
                Screen.Row("Last", [Screen.Span("2m", .detail), Screen.Span(" claude")], mark: .live),
            ]),
            .card(.bad, ["git reset --hard", "throws away changes"]),
            .note("grey words"),
            .text("plain words"),
            .next("Undo it", command: "rv undo", owner: true),
            .next("See it"),
            .error("No command \"lnk\".", label: "Every command:", commands: ["rv help all"]),
            .error("Nothing to do."),
            .empty("Nothing here yet. Add one:", command: "rv keys add"),
            .raw("raw line"),
        ])
        let text = screen.render(Ink(colorOffPalette))
        #expect(text == """
            ◆ rv why · stopped · claude · 4m ago

            ✕ Stops  throws away changes
            ✓ Checked [1.2s]
              Today   3 stopped
              ● Last    2m claude
                git reset --hard
                throws away changes
              grey words
              plain words
            > Undo it: rv undo · you, with Touch ID
            > See it
            ✕ No command "lnk".

              Every command:
                rv help all
            ✕ Nothing to do.
            > Nothing here yet. Add one: rv keys add
            raw line

            """)
        #expect(text.contains("\u{1B}") == false)
    }

    @Test func colourOnPaintsTheSameWords() {
        let screen = Screen([.header("why", pill: .stopped), .card(.bad, ["git reset --hard"])])
        let ink = Ink(Palette(for: ColorCapability(colorsEnabled: true)))
        let lines = screen.render(ink).split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0].hasPrefix(ink.title("why", state: .stopped)))
        #expect(lines[1] == "  " + ink.bar(.bad, ink.name("git reset --hard")))
        #expect(Screen().render(ink) == "")
    }
}

struct InkWrappedTests {
    @Test func aShortLineStaysWhole() {
        #expect(Ink.wrapped("git status", width: 20) == ["git status"])
    }

    @Test func aLongLineBreaksAtSpacesAndEndsInAnEllipsis() {
        let text = String(repeating: "word ", count: 30)
        let lines = Ink.wrapped(text, width: 20, maxLines: 3)
        #expect(lines.count == 3)
        #expect(lines.allSatisfy { $0.count <= 20 })
        #expect(lines.last?.hasSuffix("…") == true)
    }

    @Test func aWordLongerThanTheLineIsCut() {
        #expect(Ink.wrapped(String(repeating: "x", count: 25), width: 10, maxLines: 5).first?.count == 10)
    }
}
