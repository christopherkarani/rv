import Foundation

/// Guard posture for the whole evaluate door — packs and judge alike.
public enum GuardMode: String, Sendable {
    /// Normal operation: packs deny, judge (when on) may raise an allow.
    case enforce
    /// Everything is evaluated and logged, nothing blocks. The would-be
    /// verdict (packs, script check, judge) lands in judge-log.jsonl.
    case observe
}

/// Which judge scores a pack-allowed command.
///
/// `ft` is the Ticket 5a single-pass fine-tune (bundle
/// `models/laya-ft-v2-coreml`); `laya` is the stock three-question CoreML
/// judge (bundle `models/laya-multilingual-coreml`).
public enum JudgeEngine: String, Sendable {
    case ft
    case laya
}

/// Whether the judge runs at all (`off`, the default), only logs (`shadow`),
/// or decides (`live`). The judge is opt-in: with `judge.mode` unset it never
/// loads or scores, and rule packs alone decide. In shadow it still scores
/// every pack-allowed command and its would-be verdict lands in
/// judge-log.jsonl, but it never raises an allow. Set
/// `"judge": {"mode": "shadow"}` to measure, or `"live"` once trusted.
public enum JudgeMode: String, Sendable {
    case off
    case shadow
    case live
}

/// How long rv's stop list is under enforce (`guard.stops`). `lean` (the
/// default) stops the short list every safety tool agrees on: discarding
/// work, force-pushing, clearing stashes, deleting outside the project or
/// the root and home, disk wipes, secrets and rv's own files. Ordinary
/// cleanup inside the repository, a plain `git push`, shell writes outside
/// the repository and the rarely used disk-admin rules run and are logged
/// as would-stop (`LeanStops`). `full` stops everything the day-one packs
/// and built-in rules deny, as rv 0.3.0 did.
public enum StopList: String, Sendable, Equatable {
    case lean
    case full
}

/// How rv guards one hook host. `block` enforces, `observe` allows and logs
/// what enforcement would have blocked, `off` leaves the host unwired. A
/// host with no stored entry follows the global `guard.mode` (enforce by
/// default); a stored entry, `block` included, outranks it.
public enum HostMode: String, Sendable, Equatable, CaseIterable {
    case block
    case observe
    case off

    /// True when moving from `current` to `self` sheds oversight.
    public func isLooser(than current: HostMode) -> Bool {
        self < current
    }
}

/// Oversight order: off < observe < block.
extension HostMode: Comparable {
    public static func < (lhs: HostMode, rhs: HostMode) -> Bool {
        lhs.oversight < rhs.oversight
    }

    /// The only rank table; private so callers compare modes instead.
    private var oversight: Int {
        switch self {
        case .off: 0
        case .observe: 1
        case .block: 2
        }
    }
}

/// The owner-config keys that decide guard posture and judge engine
/// (`guard.mode`, `guard.hosts.<host>`, `judge.engine`), decoded once from
/// `config.json`. Pure: `GuardConfig.read` (RVPolicy) is the file shell.
public struct GuardConfig: Sendable, Equatable {
    /// `guard.mode`; nil when unset or unparseable.
    public var mode: GuardMode?
    /// `guard.hosts`, nested form only; unknown hosts and modes are skipped.
    public var hosts: [HookHost: HostMode]
    /// `judge.engine`; nil when unset or unparseable.
    public var judgeEngine: JudgeEngine?
    /// `judge.mode`; nil when unset or unparseable (off).
    public var judgeMode: JudgeMode?
    /// `guard.stops`; nil when unset or unparseable (lean).
    public var stops: StopList?

    /// The stop list in force: only an explicit `full` lengthens it.
    public var stopList: StopList { stops ?? .lean }

    /// Whether the judge runs at all: only an explicit `shadow` or `live`
    /// opts in. Unset and `off` are off.
    public var judgeRuns: Bool { judgeMode == .shadow || judgeMode == .live }

    /// Whether the judge's verdict decides: only an explicit `live`.
    public var judgeDecides: Bool { judgeMode == .live }

    /// `guard.temporary_blocks.<host>`: an agent's block that expires on its
    /// own. It covers `hosts[host]` while open and never replaces it.
    public var temporaryBlocks: [HookHost: GuardWindow]
    /// `guard.pause`: the owner's `rv pause`. While open every host is
    /// observed.
    public var pause: GuardWindow?
    /// `guard.timed_watches.<host>`: the owner's `rv hooks <agent> watch 30m`.
    /// While open that one host is observed; when it closes the stored
    /// `hosts[host]` is back with nothing to restore. Never longer than
    /// `GuardWindow.pauseLimit`.
    public var timedWatches: [HookHost: GuardWindow] = [:]
    /// `guard.packs_off.<pack id>`: the owner's `rv protect <tool> off 1h`.
    /// While open that pack is off; when it closes the pack is back with
    /// nothing to restore, because `[packs]` was never changed. Never longer
    /// than `GuardWindow.packOffLimit`.
    public var packsOff: [PackID: GuardWindow] = [:]
    /// `guard.observe` set to `all`: the owner's `rv observe on`. rvd
    /// decides every hook call as it would guarding, then lets it run and
    /// logs the stop as a would-stop (`ObserveAll`). Nothing is floored:
    /// unlike host observe and `rv pause`, rv's own files, secret files and
    /// commands rv cannot read run too. The hook reads the same key and
    /// never stops a call while it is set, rvd down or slow included.
    public var observesAll: Bool = false
    /// `guard.observe_since`: when `rv observe on` ran (ISO 8601), for
    /// `rv observe`'s status. Nil when unset or unreadable; never decides.
    public var observeSince: Date?
    /// `judge.since`: when `rv auto on` last turned the judge on (ISO
    /// 8601), for `rv auto`'s status. Nil when unset or unreadable; never
    /// decides.
    public var judgeSince: Date?

    public static let empty = GuardConfig()

    public init(
        mode: GuardMode? = nil,
        hosts: [HookHost: HostMode] = [:],
        judgeEngine: JudgeEngine? = nil,
        judgeMode: JudgeMode? = nil,
        temporaryBlocks: [HookHost: GuardWindow] = [:],
        pause: GuardWindow? = nil,
        stops: StopList? = nil,
        observesAll: Bool = false
    ) {
        self.mode = mode
        self.hosts = hosts
        self.judgeEngine = judgeEngine
        self.judgeMode = judgeMode
        self.temporaryBlocks = temporaryBlocks
        self.pause = pause
        self.stops = stops
        self.observesAll = observesAll
    }

    /// The agent's block of `host` in force at `now`, if any.
    public func temporaryBlock(for host: HookHost, at now: Date) -> GuardWindow? {
        guard let window = temporaryBlocks[host],
              window.isOpen(at: now, limit: GuardWindow.temporaryBlockLimit)
        else { return nil }
        return window
    }

    /// The owner's timed watch of `host` in force at `now`, if any.
    public func timedWatch(for host: HookHost, at now: Date) -> GuardWindow? {
        guard let window = timedWatches[host],
              window.isOpen(at: now, limit: GuardWindow.pauseLimit)
        else { return nil }
        return window
    }

    /// The packs the owner turned off for now, with when each comes back.
    public func packsOff(at now: Date) -> [PackID: GuardWindow] {
        packsOff.filter { $0.value.isOpen(at: now, limit: GuardWindow.packOffLimit) }
    }

    /// The owner's pause in force at `now`, if any.
    public func activePause(at now: Date) -> GuardWindow? {
        guard let pause, pause.isOpen(at: now, limit: GuardWindow.pauseLimit) else { return nil }
        return pause
    }

    /// Decodes `config.json` bytes: the one bytes-to-config entry, shared
    /// by `GuardConfig.read` and the hook's daemon-down fallback. Text that
    /// `init(validatingJSON:)` rejects is `.empty`: parsers disagree on
    /// which duplicate wins, so a duplicate never selects observe.
    public init(jsonData: Data) {
        self = GuardConfig(validatingJSON: jsonData) ?? .empty
    }

    /// Decodes `config.json` bytes, or nil when the text does not parse, is
    /// not an object, or fails `JSONDuplicateKeys` (a repeated key in any
    /// object, too deep, not UTF-8). For callers that must tell a rejected
    /// file from one with no guard keys.
    public init?(validatingJSON jsonData: Data) {
        guard JSONDuplicateKeys.allObjectKeysDistinct(jsonData),
              let root = try? JSONDecoder().decode(JSONValue.self, from: jsonData),
              case .object = root
        else { return nil }
        self.init(root)
    }

    /// Decodes a parsed `config.json`. A non-object root is `.empty`.
    ///
    /// `mode` and `judgeEngine` take the nested string when non-empty, else
    /// the flat dotted one, then lowercase and parse it. An unparseable
    /// chosen value is nil; it never falls back to the other form.
    public init(_ root: JSONValue) {
        guard case .object = root else {
            self = .empty
            return
        }
        self.init(
            mode: Self.chosenRaw(root, object: "guard", key: "mode").flatMap { GuardMode(rawValue: $0.lowercased()) },
            hosts: Self.hostModes(root),
            judgeEngine: Self.chosenRaw(root, object: "judge", key: "engine").flatMap { JudgeEngine(rawValue: $0.lowercased()) },
            judgeMode: Self.chosenRaw(root, object: "judge", key: "mode").flatMap { JudgeMode(rawValue: $0.lowercased()) },
            temporaryBlocks: Self.temporaryBlocks(root),
            pause: GuardWindow(json: root["guard"]?["pause"]),
            stops: Self.chosenRaw(root, object: "guard", key: "stops").flatMap { StopList(rawValue: $0.lowercased()) },
            observesAll: root["guard"]?["observe"]?.string == Self.observeAllValue
        )
        timedWatches = Self.windows(root, key: Self.timedWatchesKey)
        packsOff = Self.packWindows(root)
        observeSince = root["guard"]?[Self.observeSinceKey]?.string.flatMap { ISO8601DateFormatter().date(from: $0) }
        judgeSince = root["judge"]?[Self.judgeSinceKey]?.string.flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    /// The key beside `judge.mode` that dates `rv auto on`.
    public static let judgeSinceKey = "since"

    /// `guard.observe`'s one value. Exact and nested only, the form the C
    /// hook reads too (`rv_guard_config_observes_all`).
    public static let observeAllValue = "all"
    /// The key beside `guard.observe` that dates it.
    public static let observeSinceKey = "observe_since"

    /// The machine-wide mode the owner stored: no host entry, no
    /// environment, and no pause (a pause is not a posture `rv setup` keeps).
    public var machineMode: GuardMode {
        GuardModeResolution.resolveStored(self, host: nil)
    }

    /// `root[object][key]` if a non-empty string, else `root["object.key"]`
    /// if a non-empty string.
    private static func chosenRaw(_ root: JSONValue, object: String, key: String) -> String? {
        if let nested = root[object]?[key]?.string, !nested.isEmpty {
            return nested
        }
        if let flat = root["\(object).\(key)"]?.string, !flat.isEmpty {
            return flat
        }
        return nil
    }

    /// The key under `guard` that holds the owner's timed watches.
    public static let timedWatchesKey = "timed_watches"

    /// The key under `guard` that holds the packs off for now.
    public static let packsOffKey = "packs_off"

    private static func packWindows(_ root: JSONValue) -> [PackID: GuardWindow] {
        guard let entries = root["guard"]?[packsOffKey]?.asObject else { return [:] }
        var windows: [PackID: GuardWindow] = [:]
        for (key, value) in entries {
            guard let pack = PackID(validating: key), let window = GuardWindow(json: value) else { continue }
            windows[pack] = window
        }
        return windows
    }

    private static func temporaryBlocks(_ root: JSONValue) -> [HookHost: GuardWindow] {
        windows(root, key: "temporary_blocks")
    }

    private static func windows(_ root: JSONValue, key: String) -> [HookHost: GuardWindow] {
        guard let entries = root["guard"]?[key]?.asObject else { return [:] }
        var windows: [HookHost: GuardWindow] = [:]
        for (key, value) in entries {
            guard let host = HookHost(rawValue: key), let window = GuardWindow(json: value) else { continue }
            windows[host] = window
        }
        return windows
    }

    private static func hostModes(_ root: JSONValue) -> [HookHost: HostMode] {
        guard let entries = root["guard"]?["hosts"]?.asObject else { return [:] }
        var modes: [HookHost: HostMode] = [:]
        for (key, value) in entries {
            guard let host = HookHost(rawValue: key),
                  let raw = value.string,
                  let mode = HostMode(rawValue: raw.lowercased())
            else { continue }
            modes[host] = mode
        }
        return modes
    }
}

/// The guard-mode ladder: `RV_GUARD_MODE=enforce` > an open `guard.pause` >
/// an open `guard.temporary_blocks.<host>` > an open
/// `guard.timed_watches.<host>` > `guard.hosts.<host>` >
/// `guard.mode` > enforce. Callers apply the organization pin
/// (`ManagedGate.guardMode`) afterwards.
public enum GuardModeResolution {
    /// The environment can only tighten: only `enforce` (any case) is
    /// honoured, because rvd's launch environment is same-user editable.
    /// The owner's pause observes every host; an agent's temporary block
    /// enforces its host; both only while their window is open at `now`
    /// (read on every evaluation, so neither needs rvd running to end).
    public static func resolve(
        _ config: GuardConfig, host: HookHost?, environment: [String: String], now: Date
    ) -> GuardMode {
        if let raw = environment["RV_GUARD_MODE"],
           GuardMode(rawValue: raw.lowercased()) == .enforce {
            return .enforce
        }
        if config.activePause(at: now) != nil { return .observe }
        if let host, config.temporaryBlock(for: host, at: now) != nil { return .enforce }
        if let host, config.timedWatch(for: host, at: now) != nil { return .observe }
        return resolveStored(config, host: host)
    }

    /// The stored ladder alone: `guard.hosts.<host>` > `guard.mode` >
    /// enforce. A host entry of `block` is enforce; `observe` and `off` are
    /// observe (an `off` host should be unwired, so a stale hook that still
    /// fires must never block).
    public static func resolveStored(_ config: GuardConfig, host: HookHost?) -> GuardMode {
        if let host, let hostMode = config.hosts[host] {
            return hostMode == .block ? .enforce : .observe
        }
        return config.mode ?? .enforce
    }
}
