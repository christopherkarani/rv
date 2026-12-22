/// One labeled row under a help section (`setup`, `--json`, …).
public struct HelpRow: Equatable, Sendable {
    public var name: String
    public var description: String

    public init(name: String, description: String = "") {
        self.name = name
        self.description = description
    }
}

/// A headed block of help rows (`Get started`, `Flags`, …).
public struct HelpSection: Equatable, Sendable {
    public var heading: String
    public var rows: [HelpRow]
    /// When true, row names use the single “start here” accent (green).
    public var accentNames: Bool
    /// rv ink's front door: the row names on one grey line, no descriptions
    /// (`log  why  protect …`), for the commands one door down.
    public var compact: Bool

    public init(heading: String, rows: [HelpRow], accentNames: Bool = false, compact: Bool = false) {
        self.heading = heading
        self.rows = rows
        self.accentNames = accentNames
        self.compact = compact
    }
}

/// A Next-line suggestion (`rv help test`, …).
public struct HelpNextItem: Equatable, Sendable {
    public var command: String
    public var description: String

    public init(command: String, description: String) {
        self.command = command
        self.description = description
    }
}

/// Pure help page for TTY / plain CLI rendering.
public struct HelpViewModel: Equatable, Sendable {
    public var title: String
    public var blurb: String
    public var sections: [HelpSection]
    public var examples: [String]
    /// Heading above workflow / deeper-help suggestions. Default `Next`.
    public var nextHeading: String
    public var next: [HelpNextItem]
    /// rv ink's front door (Vercel-style `rv --help`): a grey version line,
    /// the usage line, groups ending in a colon, `next` as Examples written
    /// as jobs, and `footer` last. Other pages keep the page layout.
    public var front: Bool
    /// The grey line on top of the front door: `rv 0.4.0`.
    public var version: String
    /// The front door's last line: `Every command, old names too: rv help all`.
    public var footer: HelpNextItem?
    /// After the footer on the same line: `· every command: rv help all`.
    public var footerTail: HelpNextItem?
    /// Where this machine stands, after the front door's version.
    public var standing: HelpStanding?
    /// rv ink's short page for one word: `◆ rv keys  blurb`, Usage with
    /// commands blue, Examples as jobs on one line each, `footer` last.
    public var short: Bool

    public init(
        title: String,
        blurb: String,
        sections: [HelpSection] = [],
        examples: [String] = [],
        nextHeading: String = "Next",
        next: [HelpNextItem] = [],
        front: Bool = false,
        version: String = "",
        footer: HelpNextItem? = nil,
        footerTail: HelpNextItem? = nil,
        standing: HelpStanding? = nil,
        short: Bool = false
    ) {
        self.title = title
        self.blurb = blurb
        self.sections = sections
        self.examples = examples
        self.nextHeading = nextHeading
        self.next = next
        self.front = front
        self.version = version
        self.footer = footer
        self.footerTail = footerTail
        self.standing = standing
        self.short = short
    }
}

/// Where this machine stands, read from local files only (no wait on rvd):
/// the top line of `rv --help`.
public enum HelpStanding: Equatable, Sendable {
    /// `● 10 agents covered`.
    case covered(agents: Int)
    /// `◐ observing 10 agents · rv observe off` (`rv observe on`).
    case observing(agents: Int)
    /// `◐ not set up · start here: rv claude`.
    case notSetUp(start: String)
}
