import Foundation
import RVDomain

/// C6 "Start guarding, with receipts": what guarding would have changed
/// over the week, and the agents one word would guard (v2 Reimagined,
/// scene 06). A value.
///
/// Unwired in 0.4.0: rv has one posture, so no surface offers guarding
/// (bare `rv guard` and rv term's card are gone). Kept, unused, until the
/// launch settles; delete it then.
///
/// Only `StartGuardingGate` makes one, and only while the Laya judge
/// decides (`judge.mode: live`) and the owner is at a terminal. While the
/// judge is in shadow (the default) there is no offer at all, and nothing
/// a surface shows may suggest leaving shadow.
public struct StartGuardingOffer: Sendable, Equatable {
    /// The agents rv watches today, in setup order: the ones the flip guards.
    public var agents: [HookHost]
    /// Days of watching the receipts cover.
    public var days: Int
    /// Commands checked in those days.
    public var commandsChecked: Int
    /// Commands guarding would have stopped (or asked about).
    public var wouldStop: Int
    /// The would-stops by rule pack, most first (`core.git` 6, `core.filesystem` 5).
    public var wouldStopByPack: [PackCount]
    /// Stops the owner unlocked (`rv unlock`) in those days.
    public var unlocked: Int

    public struct PackCount: Sendable, Equatable {
        /// `core.git`.
        public var pack: String
        public var count: Int

        public init(pack: String, count: Int) {
            self.pack = pack
            self.count = count
        }
    }

    public init(
        agents: [HookHost], days: Int, commandsChecked: Int, wouldStop: Int, wouldStopByPack: [PackCount],
        unlocked: Int
    ) {
        self.agents = agents
        self.days = days
        self.commandsChecked = commandsChecked
        self.wouldStop = wouldStop
        self.wouldStopByPack = wouldStopByPack
        self.unlocked = unlocked
    }
}

/// Whether rv may offer to start guarding: the hard gate (C6). Pure: the
/// caller reads the config, the terminal and the logs; this decides.
public enum StartGuardingGate {
    /// Why there is no offer. Never shown to a person as a reason: a closed
    /// gate keeps today's behaviour, so no surface nudges the judge out of
    /// shadow.
    public enum Closed: Sendable, Equatable {
        /// `judge.mode` is not `live` (shadow is the default).
        case judgeInShadow
        /// Not the owner at a terminal (a pipe, a script, an agent).
        case notOwnerAtTerminal
        /// An organization policy already pins guarding.
        case organizationPins
        /// The owner's `rv pause` is open.
        case paused
        /// No wired agent is watched: nothing to guard.
        case nothingWatched
        /// The decision log does not cover a whole week yet.
        case notAWeekYet
    }

    public enum Verdict: Sendable, Equatable {
        case offer(StartGuardingOffer)
        case closed(Closed)
    }

    /// The checks that need nothing but the config and the terminal, first,
    /// so a closed gate reads no log: nil when they pass.
    public static func precheck(judgeMode: JudgeMode?, ownerAtTerminal: Bool) -> Closed? {
        guard judgeMode == .live else { return .judgeInShadow }
        guard ownerAtTerminal else { return .notOwnerAtTerminal }
        return nil
    }

    /// The whole gate. `watching` is every wired agent rv watches today;
    /// `unlocked` the week's `rv unlock` overrides.
    public static func evaluate(
        judgeMode: JudgeMode?, ownerAtTerminal: Bool, organizationPinsEnforce: Bool, paused: Bool,
        watching: [HookHost], week: WeekTally, unlocked: Int
    ) -> Verdict {
        if let closed = precheck(judgeMode: judgeMode, ownerAtTerminal: ownerAtTerminal) { return .closed(closed) }
        if organizationPinsEnforce { return .closed(.organizationPins) }
        if paused { return .closed(.paused) }
        guard watching.isEmpty == false else { return .closed(.nothingWatched) }
        guard week.coversWeek, let checked = week.commandsChecked else { return .closed(.notAWeekYet) }
        let packs = week.wouldStopByPack
            .map { StartGuardingOffer.PackCount(pack: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.pack < $1.pack }
        return .offer(StartGuardingOffer(
            agents: HookHost.setupSlotOrder.filter(watching.contains), days: WeekTally.dayCount,
            commandsChecked: checked, wouldStop: week.wouldStop, wouldStopByPack: packs, unlocked: unlocked))
    }

    /// `rv unlock` overrides in `audit` from `since` on (`command.override`
    /// with `override: allowOnce`).
    public static func unlocks(in audit: [AuditEvent], since: Date) -> Int {
        audit.filter { $0.kind == .commandOverride && $0.time >= since && $0.detail["override"] == "allowOnce" }.count
    }
}
