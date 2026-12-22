/// stdin/stdout TTY pair used for browse and color.
public struct TTYPair: Equatable, Sendable {
    public var stdinIsTTY: Bool
    public var stdoutIsTTY: Bool

    public init(stdinIsTTY: Bool, stdoutIsTTY: Bool) {
        self.stdinIsTTY = stdinIsTTY
        self.stdoutIsTTY = stdoutIsTTY
    }

    /// Both descriptors are TTYs — one half of browse eligibility.
    public var isBrowseEligible: Bool {
        stdinIsTTY && stdoutIsTTY
    }

    /// stdout is a TTY.
    public var canCarryColor: Bool {
        stdoutIsTTY
    }
}

/// Flags that force robot, kill browse, or kill color.
public struct OutputForbid: Equatable, Sendable {
    /// Color-off request: `--no-color`, `NO_COLOR`, or `TERM=dumb`.
    public struct NoColor: Equatable, Sendable {
        public var flag: Bool
        public var env: Bool
        public var termDumb: Bool

        public init(flag: Bool, env: Bool, termDumb: Bool) {
            self.flag = flag
            self.env = env
            self.termDumb = termDumb
        }

        /// Any color-off request disables ANSI.
        public var canCarryColor: Bool { !(flag || env || termDumb) }
    }

    public var json: Bool
    public var robot: Bool
    public var plain: Bool
    public var ci: Bool
    public var noColor: NoColor

    public init(json: Bool, robot: Bool, plain: Bool, ci: Bool, noColor: NoColor) {
        self.json = json
        self.robot = robot
        self.plain = plain
        self.ci = ci
        self.noColor = noColor
    }

    /// None of json / robot / plain / CI / `NO_COLOR` are set.
    public var isBrowseEligible: Bool {
        !json && !robot && !plain && !ci && !noColor.env
    }

    /// Pretty/browse color is off for plain, CI, or any color-off request.
    public var canCarryColor: Bool {
        !plain && !ci && noColor.canCarryColor
    }
}

public struct ThemeProbe: Equatable, Sendable {
    public var terminal: TTYPair
    public var forbid: OutputForbid
    public var columns: Int
    /// Terminal background the palette is drawn for. `.dark` unless
    /// `BackgroundProbe` found a light one or `RV_THEME` said so.
    public var background: TerminalBackground
    /// How many colours stdout's terminal draws (truecolor gets the exact
    /// Vercel hues).
    public var depth: ColorDepth
    /// Links, tab progress, title and notifications (`TerminalPowers`).
    public var powers: TerminalPowers

    public var stdinIsTTY: Bool { terminal.stdinIsTTY }
    public var stdoutIsTTY: Bool { terminal.stdoutIsTTY }
    public var jsonFlag: Bool { forbid.json }
    public var robotFlag: Bool { forbid.robot }
    public var plainFlag: Bool { forbid.plain }
    public var noColorFlag: Bool { forbid.noColor.flag }
    public var ci: Bool { forbid.ci }
    public var noColorEnv: Bool { forbid.noColor.env }
    public var termDumb: Bool { forbid.noColor.termDumb }

    /// Both TTY and none of the browse forbids.
    public var isBrowseEligible: Bool {
        terminal.isBrowseEligible && forbid.isBrowseEligible
    }

    public init(
        terminal: TTYPair,
        forbid: OutputForbid,
        columns: Int = 80,
        background: TerminalBackground = .dark,
        depth: ColorDepth = .ansi256,
        powers: TerminalPowers = .none
    ) {
        self.terminal = terminal
        self.forbid = forbid
        self.columns = max(16, columns)
        self.background = background
        self.depth = depth
        self.powers = powers
    }

    /// The palette for this probe in `mode`: colour, background, depth and links.
    public func palette(mode: OutputMode) -> Palette {
        Palette(
            for: ColorCapability(probe: self, mode: mode),
            background: background,
            depth: depth,
            hyperlinks: powers.links && mode == .pretty
        )
    }

    /// Spec-locked 10-field construction. Prefer `init(terminal:forbid:columns:)`.
    public init(
        stdinIsTTY: Bool,
        stdoutIsTTY: Bool,
        jsonFlag: Bool,
        robotFlag: Bool,
        plainFlag: Bool,
        noColorFlag: Bool,
        ci: Bool,
        noColorEnv: Bool,
        termDumb: Bool,
        columns: Int = 80
    ) {
        self.init(
            terminal: TTYPair(stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY),
            forbid: OutputForbid(
                json: jsonFlag,
                robot: robotFlag,
                plain: plainFlag,
                ci: ci,
                noColor: OutputForbid.NoColor(flag: noColorFlag, env: noColorEnv, termDumb: termDumb)
            ),
            columns: columns
        )
    }
}
