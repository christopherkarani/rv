import Foundation
import RVDomain
import RVHistory

/// The week's decision log counted per exact command and folder: the
/// evidence `rv rule suggest` reads. A small value with no I/O. Kept apart
/// from RVHistory's `WeekTally` (what `rv week` shows) until it can adopt it.
///
/// Who did what matters here. A stop and a would-stop are things an
/// agent did; an allow-once spent (`DecisionOverride.Kind.allowOnce`,
/// what `rv unlock` and `rv allow-once` plant after rvd's owner check) is
/// the only thing the owner did. They are counted apart, so a reader can
/// never take an agent's retries for the owner's say-so.
package struct SuggestionEvidence: Sendable, Equatable {
    /// One exact command in one folder, as the log shows them (redacted,
    /// home as `~`).
    package struct Key: Sendable, Hashable, Comparable {
        package var command: String
        package var folder: String

        package init(command: String, folder: String) {
            self.command = command
            self.folder = folder
        }

        package static func < (lhs: Key, rhs: Key) -> Bool {
            (lhs.command, lhs.folder) < (rhs.command, rhs.folder)
        }
    }

    package struct Counts: Sendable, Equatable {
        /// Guarding stopped it (or asked).
        package var stopped = 0
        /// Watch mode let it run; guarding would have stopped it.
        package var wouldStop = 0
        /// The owner let it through once (an allow-once grant spent).
        package var ownerAllowed = 0
        /// Every rule that stopped, would have stopped, or was let through.
        package var rules: Set<String> = []
        /// The agents it came from.
        package var hosts: Set<String> = []
        /// Every row kept this command exactly as it reads now: redacting
        /// it again on read changed nothing (no hidden scalar dropped, no
        /// secret newly redacted). Only such a command is shown as the
        /// command the owner saw.
        package var readsAsLogged = true

        package init(
            stopped: Int = 0, wouldStop: Int = 0, ownerAllowed: Int = 0, rules: Set<String> = [],
            hosts: Set<String> = [], readsAsLogged: Bool = true
        ) {
            self.stopped = stopped
            self.wouldStop = wouldStop
            self.ownerAllowed = ownerAllowed
            self.rules = rules
            self.hosts = hosts
            self.readsAsLogged = readsAsLogged
        }
    }

    package var commands: [Key: Counts]

    package init(commands: [Key: Counts] = [:]) {
        self.commands = commands
    }

    /// Counts shell rows that name a command and a folder. A row with
    /// neither a stop, a would-stop nor an owner's allow-once adds nothing.
    /// Commands are redacted again on read (`DecisionRedaction`), as
    /// `rv log` does, so an older row is held to today's redactor.
    package init(records: [DecisionRecord], home: HomePath?) {
        var commands: [Key: Counts] = [:]
        for record in records {
            guard record.tool == .bash, let raw = record.command, let folder = record.cwd,
                  let event = Event(record)
            else { continue }
            let command = DecisionRedaction.command(raw, home: home)
            guard command.isEmpty == false else { continue }
            let key = Key(command: command, folder: DecisionRedaction.path(folder, home: home))
            var counts = commands[key] ?? Counts()
            switch event.kind {
            case .stopped: counts.stopped += 1
            case .wouldStop: counts.wouldStop += 1
            case .ownerAllowed: counts.ownerAllowed += 1
            }
            if event.rule.isEmpty == false { counts.rules.insert(event.rule) }
            counts.hosts.insert(record.host.rawValue)
            if raw != command { counts.readsAsLogged = false }
            commands[key] = counts
        }
        self.commands = commands
    }

    /// What one row says, or nil when it says nothing a tally counts.
    struct Event {
        enum Kind { case stopped, wouldStop, ownerAllowed }
        var kind: Kind
        var rule: String

        init?(_ record: DecisionRecord) {
            switch (record.verdict, record.wouldBe, record.override) {
            case (.denied, _, _), (.refused, _, _):
                self.init(kind: .stopped, rule: record.rule ?? "")
            case (.allowed, let wouldBe?, _) where wouldBe.verdict != .allowed:
                self.init(kind: .wouldStop, rule: wouldBe.rule)
            case (.allowed, _, let override?) where override.kind == .allowOnce:
                self.init(kind: .ownerAllowed, rule: override.rule)
            case (.allowed, _, _):
                return nil
            }
        }

        init(kind: Kind, rule: String) {
            self.kind = kind
            self.rule = rule
        }
    }
}
