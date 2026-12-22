public struct RegexInk: Equatable, Sendable {
    public var meta: String
    public var escape: String
    public var name: String

    public init(meta: String, escape: String, name: String) {
        self.meta = meta
        self.escape = escape
        self.name = name
    }

    public static let off = RegexInk(meta: "", escape: "", name: "")
}

public struct Palette: Equatable, Sendable {
    public var colorsEnabled: Bool
    public var reset: String
    public var fact: String
    public var muted: String
    public var deny: String
    public var allow: String
    public var heading: String
    public var mark: String
    public var trace: String
    public var silver: String
    public var regex: RegexInk
    /// rv ink's blue for a command the person can type (`Ink.command`).
    public var command: String
    /// The bold look (Chris, 2026-12-20): the verdict pills.
    public var pillBad: String
    public var pillGood: String
    public var pillWarn: String
    public var pillOff: String
    /// The grey behind the row under the cursor (`Ink.selected`).
    public var selection: String
    /// The faint ground under the row a person is on.
    public var picked: String
    /// The terminal draws OSC 8 links (`Ink.link`). Off unless
    /// `TerminalPowers` found a terminal that does.
    public var hyperlinks: Bool

    public init(
        colorsEnabled: Bool,
        reset: String,
        fact: String,
        muted: String,
        deny: String,
        allow: String,
        heading: String,
        mark: String,
        trace: String,
        silver: String,
        regex: RegexInk,
        command: String = "",
        pillBad: String = "",
        pillGood: String = "",
        pillWarn: String = "",
        pillOff: String = "",
        selection: String = "",
        picked: String = "",
        hyperlinks: Bool = false
    ) {
        self.colorsEnabled = colorsEnabled
        self.reset = reset
        self.fact = fact
        self.muted = muted
        self.deny = deny
        self.allow = allow
        self.heading = heading
        self.mark = mark
        self.trace = trace
        self.silver = silver
        self.regex = regex
        self.command = command
        self.pillBad = pillBad
        self.pillGood = pillGood
        self.pillWarn = pillWarn
        self.pillOff = pillOff
        self.selection = selection
        self.picked = picked
        self.hyperlinks = hyperlinks
    }
}

extension Palette {
    /// Color-off palette is identity strings so renderers never emit CSI.
    /// A light background swaps the inks that wash out on white for darker
    /// ones. One look (2026-12-20): the old cyan `heading` and ANSI-blue
    /// `trace` are retired; they now paint as bold and as the command blue,
    /// so every screen uses the same six inks. Truecolor terminals get the
    /// Vercel palette's exact hues; every other depth keeps the 256 set.
    public init(
        for capability: ColorCapability,
        background: TerminalBackground = .dark,
        depth: ColorDepth = .ansi256,
        hyperlinks: Bool = false
    ) {
        if !capability.colorsEnabled {
            self.init(
                colorsEnabled: false,
                reset: "",
                fact: "",
                muted: "",
                deny: "",
                allow: "",
                heading: "",
                mark: "",
                trace: "",
                silver: "",
                regex: .off
            )
            return
        }
        let hues = Hues(background: background, truecolor: depth == .truecolor)
        self.init(
            colorsEnabled: true,
            reset: "\u{001B}[0m",
            fact: "\u{001B}[1m",
            muted: "\u{001B}[2m",
            deny: "\u{001B}[1;" + hues.red + "m",
            allow: "\u{001B}[1;" + hues.green + "m",
            heading: "\u{001B}[1m",
            mark: "\u{001B}[1;" + hues.amber + "m",
            trace: "\u{001B}[" + hues.blue + "m",
            silver: "\u{001B}[" + hues.grey + "m",
            regex: RegexInk(
                meta: "\u{001B}[1;" + hues.amber + "m",
                escape: "\u{001B}[" + hues.blue + "m",
                name: "\u{001B}[35m"
            ),
            command: "\u{001B}[" + hues.blue + "m",
            pillBad: "\u{001B}[1;" + hues.onPill + ";" + hues.redBack + "m",
            pillGood: "\u{001B}[1;" + hues.onPill + ";" + hues.greenBack + "m",
            pillWarn: "\u{001B}[1;" + hues.onPill + ";" + hues.amberBack + "m",
            pillOff: "\u{001B}[1;7;2m",
            selection: "\u{001B}[" + hues.rowBack + "m",
            picked: "\u{001B}[" + hues.rowBack + "m",
            hyperlinks: hyperlinks
        )
    }

    /// The SGR colour parameters for one background and depth.
    struct Hues {
        var red, green, amber, blue, grey: String
        var redBack, greenBack, amberBack, onPill: String
        var rowBack: String

        init(background: TerminalBackground, truecolor: Bool) {
            switch (background, truecolor) {
            case (.light, true):
                red = "38;2;217;45;54"; green = "38;2;26;138;74"; amber = "38;2;163;82;0"
                blue = "38;2;0;104;214"; grey = "38;2;107;107;107"
                redBack = "48;2;217;45;54"; greenBack = "48;2;26;138;74"; amberBack = "48;2;163;82;0"
                onPill = "38;2;255;255;255"; rowBack = "48;2;232;232;237"
            case (.light, false):
                red = "31"; green = "38;5;28"; amber = "38;5;130"; blue = "38;5;25"; grey = "38;5;240"
                redBack = "48;5;160"; greenBack = "48;5;28"; amberBack = "48;5;130"; onPill = "38;5;231"; rowBack = "48;5;254"
            case (_, true):
                red = "38;2;255;97;102"; green = "38;2;69;212;131"; amber = "38;2;245;176;65"
                blue = "38;2;82;168;255"; grey = "38;2;143;143;143"
                redBack = "48;2;255;97;102"; greenBack = "48;2;69;212;131"; amberBack = "48;2;245;176;65"
                onPill = "38;2;0;0;0"; rowBack = "48;2;37;36;46"
            case (_, false):
                red = "31"; green = "32"; amber = "33"; blue = "38;5;75"; grey = "38;5;244"
                redBack = "48;5;203"; greenBack = "48;5;78"; amberBack = "48;5;215"; onPill = "38;5;16"; rowBack = "48;5;236"
            }
        }
    }
}

/// Spec name. Prefer `Palette(for:)`.
@available(*, deprecated, renamed: "Palette.init(for:)")
public func palette(for capability: ColorCapability) -> Palette {
    Palette(for: capability)
}

public let colorOffPalette = Palette(for: ColorCapability(colorsEnabled: false))
