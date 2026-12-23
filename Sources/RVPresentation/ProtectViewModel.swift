import RVDomain

/// Bare `rv protect` (mockup https://claude.ai/artifact/N6jDhJVBEWzJvKYcPjGEQx,
/// approved 22 Dec 2026): what rv is guarding, in names a person says, and
/// what each tool stopped this week. Values only; RVService fills it,
/// RVTUI paints it.
public struct ProtectOverview: Equatable, Sendable {
    /// One protected tool.
    public struct Tool: Equatable, Sendable {
        public var name: String
        /// Grey: the commands it stops, short. Nil when rv has no short line.
        public var stops: String?
        /// Stops in the last seven days (would-stops while watching). Nil
        /// when there is no log to count from.
        public var stopped: Int?
        public var requiredByTeam: Bool
        /// `1 of 9 packs on`, when only some of the tool's packs are.
        public var part: String?

        public init(name: String, stops: String?, stopped: Int?, requiredByTeam: Bool = false, part: String? = nil) {
            self.name = name
            self.stops = stops
            self.stopped = stopped
            self.requiredByTeam = requiredByTeam
            self.part = part
        }
    }

    /// A tool the owner turned off: never left out of the list.
    public struct Off: Equatable, Sendable {
        public var name: String
        /// `15:40`, when it comes back by itself.
        public var until: String?
        /// What turns it back on now.
        public var command: String

        public init(name: String, until: String?, command: String) {
            self.name = name
            self.until = until
            self.command = command
        }
    }

    /// One of the owner's sentence rules.
    public struct Rule: Equatable, Sendable {
        /// The sentence as saved, or what rv understood when none was kept.
        public var words: String
        /// Minutes left for an agent's rule that ends on its own.
        public var minutesLeft: Int?
        public var stopped: Int?

        public init(words: String, minutesLeft: Int? = nil, stopped: Int? = nil) {
            self.words = words
            self.minutesLeft = minutesLeft
            self.stopped = stopped
        }
    }

    /// One of the owner's packs that did not load.
    public struct Broken: Equatable, Sendable {
        public var name: String
        public var why: String
        /// What to type to see what is wrong.
        public var command: String

        public init(name: String, why: String, command: String) {
            self.name = name
            self.why = why
            self.command = command
        }
    }

    /// Tools that are on: the ones on from the start, then the others.
    public var tools: [Tool]
    public var rules: [Rule]
    public var off: [Off]
    public var broken: [Broken]
    /// How many tools found on this Mac are off (and not in `off`).
    public var found: Int
    /// Observe mode: nothing stops.
    public var observing: Bool
    /// What rv says about the `[packs]` lines it skips (several lines per
    /// skipped line: where, why, and what to do).
    public var skippedLines: [String]
    /// How many `[packs]` lines rv skips.
    public var skippedCount: Int
    /// config.toml exists but rv can't read it: every bundled pack is on.
    public var configUnreadable: Bool
    public var configFile: String
    /// Every tool rv knows (bundled and the owner's).
    public var known: Int

    public init(
        tools: [Tool], rules: [Rule] = [], off: [Off] = [], broken: [Broken] = [], found: Int = 0,
        observing: Bool = false, skippedLines: [String] = [], skippedCount: Int = 0, configUnreadable: Bool = false,
        configFile: String = "", known: Int
    ) {
        self.tools = tools
        self.rules = rules
        self.off = off
        self.broken = broken
        self.found = found
        self.observing = observing
        self.skippedLines = skippedLines
        self.skippedCount = skippedCount
        self.configUnreadable = configUnreadable
        self.configFile = configFile
        self.known = known
    }
}

/// One tool: `rv protect git` when it is on, and `--details`.
public struct ProtectDetails: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case on
        case off
        /// Off, and back on by itself at this time (`15:40`).
        case offUntil(String)
    }

    public struct Check: Equatable, Sendable {
        /// A command it stops, from the rule's own examples.
        public var command: String
        /// Grey: what would happen, plain words.
        public var harm: String
        /// Stops in the last seven days.
        public var stopped: Int

        public init(command: String, harm: String, stopped: Int = 0) {
            self.command = command
            self.harm = harm
            self.stopped = stopped
        }
    }

    /// Something the owner lets run: a command, where, and since when.
    public struct Allowed: Equatable, Sendable {
        public var command: String
        /// `in shop, since 14 Dec`.
        public var note: String

        public init(command: String, note: String) {
            self.command = command
            self.note = note
        }
    }

    public var name: String
    public var tool: String
    public var state: State
    public var observing: Bool
    /// What stopped most this week first, then worst first.
    public var checks: [Check]
    /// Commands that run once rv has kept a way back.
    public var undoable: [String]
    public var allowed: [Allowed]
    /// The command the "allow one" hint names, when it can be allowed.
    public var allowExample: String?

    public init(
        name: String, tool: String, state: State, observing: Bool = false, checks: [Check], undoable: [String] = [],
        allowed: [Allowed] = [], allowExample: String? = nil
    ) {
        self.name = name
        self.tool = tool
        self.state = state
        self.observing = observing
        self.checks = checks
        self.undoable = undoable
        self.allowed = allowed
        self.allowExample = allowExample
    }
}
