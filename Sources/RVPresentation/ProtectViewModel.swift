import RVDomain

/// Bare `rv protect` (mockup https://claude.ai/artifact/SWuCunYJVTBKNGmwj42E8V):
/// what rv is guarding, in names a person says. Values only; RVService
/// fills it, RVTUI paints it.
public struct ProtectOverview: Equatable, Sendable {
    /// One protected tool.
    public struct Tool: Equatable, Sendable {
        public var name: String
        /// Grey: the commands it stops, short. Nil when rv has no short line.
        public var stops: String?
        public var checks: Int
        public var requiredByTeam: Bool

        public init(name: String, stops: String?, checks: Int, requiredByTeam: Bool = false) {
            self.name = name
            self.stops = stops
            self.checks = checks
            self.requiredByTeam = requiredByTeam
        }
    }

    /// One of the owner's sentence rules.
    public struct Rule: Equatable, Sendable {
        /// The sentence as saved, or what rv understood when none was kept.
        public var words: String
        /// Minutes left for an agent's rule that ends on its own.
        public var minutesLeft: Int?

        public init(words: String, minutesLeft: Int? = nil) {
            self.words = words
            self.minutesLeft = minutesLeft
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

    /// Day-one packs that are on.
    public var fromTheStart: [Tool]
    /// Packs the owner (or an agent) turned on, and custom packs.
    public var added: [Tool]
    public var rules: [Rule]
    public var broken: [Broken]
    /// Tools found on this Mac's PATH whose pack is off, by display name.
    public var notYet: [String]
    /// The typed name for the first of `notYet`, for the next command.
    public var notYetCommand: String?
    /// guard.mode is observe: nothing stops.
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
        fromTheStart: [Tool], added: [Tool], rules: [Rule], broken: [Broken] = [], notYet: [String] = [],
        notYetCommand: String? = nil, observing: Bool = false, skippedLines: [String] = [], skippedCount: Int = 0, configUnreadable: Bool = false,
        configFile: String = "", known: Int
    ) {
        self.fromTheStart = fromTheStart
        self.added = added
        self.rules = rules
        self.broken = broken
        self.notYet = notYet
        self.notYetCommand = notYetCommand
        self.observing = observing
        self.skippedLines = skippedLines
        self.skippedCount = skippedCount
        self.configUnreadable = configUnreadable
        self.configFile = configFile
        self.known = known
    }

    /// Tools on, counting both groups.
    public var toolCount: Int { fromTheStart.count + added.count }
}

/// `rv protect --all`: every tool, grouped by kind.
public struct ProtectCatalog: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var name: String
        public var on: Bool

        public init(name: String, on: Bool) {
            self.name = name
            self.on = on
        }
    }

    public struct Kind: Equatable, Sendable {
        public var name: String
        public var tools: [Entry]

        public init(name: String, tools: [Entry]) {
            self.name = name
            self.tools = tools
        }
    }

    public var kinds: [Kind]

    public init(kinds: [Kind]) {
        self.kinds = kinds
    }

    public var total: Int { kinds.reduce(0) { $0 + $1.tools.count } }
    public var on: Int { kinds.reduce(0) { $0 + $1.tools.filter(\.on).count } }
}

/// What one tool stops: `rv protect redis` when it is already on, and
/// `rv protect redis --details`.
public struct ProtectDetails: Equatable, Sendable {
    public struct Check: Equatable, Sendable {
        /// A command it stops, from the rule's own examples.
        public var command: String
        /// Grey: what would happen, plain words.
        public var harm: String

        public init(command: String, harm: String) {
            self.command = command
            self.harm = harm
        }
    }

    public var name: String
    public var tool: String
    public var on: Bool
    /// Worst first.
    public var checks: [Check]

    public init(name: String, tool: String, on: Bool, checks: [Check]) {
        self.name = name
        self.tool = tool
        self.on = on
        self.checks = checks
    }
}
