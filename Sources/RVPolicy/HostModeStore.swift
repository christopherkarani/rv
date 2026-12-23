import Foundation
import RVDomain
import RVFileStore
import RVHistory

/// What `config.json` stores under `guard.hosts` (`HostModeStore.read`).
public enum StoredHostModes: Sendable, Equatable {
    /// The file is missing, or `GuardConfig` accepts it.
    case entries([HookHost: HostMode])
    /// The file exists but could not be read, or `GuardConfig` rejects it.
    case unreadable

    /// The stored mode for `host`: its entry, else `block` (a host with no
    /// entry follows `guard.mode`; reading it as `block` means pinning
    /// `observe` over a global observe still needs the owner), else
    /// `ifUnreadable` when the file is unreadable.
    public func mode(for host: HookHost, ifUnreadable: HostMode) -> HostMode {
        switch self {
        case .entries(let entries): entries[host] ?? .block
        case .unreadable: ifUnreadable
        }
    }
}

/// Why a timed watch was not stored. Nothing changed in either case.
public enum TimedWatchWriteError: Error {
    case file(OwnerConfigWriteError)
    case unrecorded(ConfigChangeUnrecorded)
}

/// `guard.hosts` in `~/.config/rv/config.json`:
/// `{"guard": {"hosts": {"claude": "observe", "cursor": "off"}}}`.
/// Unknown host keys and unknown values read as no entry.
public struct HostModeStore: Sendable {
    public var configDirectory: URL

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    public var configFile: URL {
        configDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    /// The stored `guard.hosts` entries. A missing file has none. A file
    /// that exists but cannot be read, or that `GuardConfig` rejects (not
    /// JSON, not an object, a repeated key, too deep, not UTF-8), is
    /// `.unreadable`, never "no entries": rvd reads such a file as
    /// enforce, and each caller picks the conservative reading for its own
    /// question.
    public func read() -> StoredHostModes {
        let data: Data
        do {
            data = try Data(contentsOf: configFile)
        } catch CocoaError.fileReadNoSuchFile {
            return .entries([:])
        } catch {
            return .unreadable
        }
        guard let config = GuardConfig(validatingJSON: data) else { return .unreadable }
        return .entries(config.hosts)
    }

    /// Writes one host's entry, `block` included: an explicit `block` must
    /// outrank a global `guard.mode: observe`. Every other key is kept.
    /// Written through `MachineConfigJSON.set`: a config that is not an
    /// object, text `JSONDuplicateKeys` rejects, or a non-object `guard` /
    /// `guard.hosts` throws `OwnerConfigWriteError.unreadable` and nothing
    /// is written. Records `config.changed` (`guard.hosts.<host>`)
    /// write-ahead when the stored entry changes. `beforeWrite` runs after
    /// that record and before the file moves (`rv host mode <host> off`
    /// detaches the hooks there, so an unrecorded `off` never unwires a host).
    public func save(
        _ mode: HostMode, for host: HookHost, by authority: borrowing ChangeAuthority,
        beforeWrite: () throws -> Void = {}
    ) throws {
        let setting = MachineConfigJSON.Setting(
            keyPath: ["guard", "hosts", host.rawValue], describe: Self.describe,
            direction: { prior, _ in Self.direction(from: Self.describe(prior), to: mode) })
        try MachineConfigJSON.set(
            .string(mode.rawValue), for: setting, in: configFile, by: authority, beforeWrite: beforeWrite)
    }

    /// The whole decoded guard config, or nil when the file exists but
    /// cannot be read or `GuardConfig` rejects it (as `read` is `.unreadable`).
    public func readGuardConfig() -> GuardConfig? {
        let data: Data
        do {
            data = try Data(contentsOf: configFile)
        } catch CocoaError.fileReadNoSuchFile {
            return .empty
        } catch {
            // swallow: nil is `.unreadable`; every writer refuses it and pause/mode stop
            return nil
        }
        return GuardConfig(validatingJSON: data)
    }

    /// Stores an agent's block of `host` that holds only for `window`
    /// (`guard.temporary_blocks.<host>`). `guard.hosts.<host>` is left as it
    /// is: when the window closes, that stored mode is back with nothing to
    /// restore. Recorded as a tightening, with the same refusals as `save`.
    public func saveTemporaryBlock(for host: HookHost, window: GuardWindow) throws {
        let setting = MachineConfigJSON.Setting(
            keyPath: Self.temporaryBlockKeyPath(host), describe: Self.describeTemporaryBlock,
            direction: { _, _ in .tightening })
        try MachineConfigJSON.set(window.json, for: setting, in: configFile, by: .notAsked)
    }

    /// Ends `host`'s open temporary block at `now` (the owner loosening it
    /// early). The record stays, ended, so the cooldown counts from `now`.
    /// Recorded as a loosening.
    public func endTemporaryBlock(
        for host: HookHost, window: GuardWindow, at now: Date, by authority: borrowing ChangeAuthority
    ) throws {
        let setting = MachineConfigJSON.Setting(
            keyPath: Self.temporaryBlockKeyPath(host), describe: Self.describeTemporaryBlock,
            direction: { _, _ in .loosening })
        try MachineConfigJSON.set(window.ended(at: now).json, for: setting, in: configFile, by: authority)
    }

    /// Removes `host`'s temporary block. `direction` is how the removal
    /// reads in the audit trail: a loosening when the owner ends an open
    /// block, a tightening when a permanent `block` replaces it.
    public func clearTemporaryBlock(
        for host: HookHost, direction: ConfigChangeAudit.Direction, by authority: borrowing ChangeAuthority
    ) throws {
        let setting = MachineConfigJSON.Setting(
            keyPath: Self.temporaryBlockKeyPath(host), describe: Self.describeTemporaryBlock,
            direction: { _, _ in direction })
        try MachineConfigJSON.set(nil, for: setting, in: configFile, by: authority)
    }

    /// Stores the owner's timed watch of `host` (`guard.timed_watches.<host>`,
    /// `rv hooks <agent> watch 30m`): that host observes while `window` is
    /// open, then its stored mode is back with nothing to restore. Recorded
    /// as a loosening, on the owner's word.
    public func saveTimedWatch(
        for host: HookHost, window: GuardWindow, by authority: borrowing ChangeAuthority
    ) throws(TimedWatchWriteError) {
        try writeTimedWatch(window.json, for: host, direction: .loosening, by: authority)
    }

    /// Ends `host`'s timed watch now: a tightening, needing no owner.
    public func clearTimedWatch(for host: HookHost) throws(TimedWatchWriteError) {
        try writeTimedWatch(nil, for: host, direction: .tightening, by: .notAsked)
    }

    private func writeTimedWatch(
        _ value: JSONValue?, for host: HookHost, direction: ConfigChangeAudit.Direction,
        by authority: borrowing ChangeAuthority
    ) throws(TimedWatchWriteError) {
        let setting = MachineConfigJSON.Setting(
            keyPath: ["guard", GuardConfig.timedWatchesKey, host.rawValue], describe: Self.describeTimedWatch,
            direction: { _, _ in direction })
        do {
            try MachineConfigJSON.set(value, for: setting, in: configFile, by: authority)
        } catch let error as OwnerConfigWriteError {
            throw .file(error)
        } catch let error as ConfigChangeUnrecorded {
            throw .unrecorded(error)
        } catch {
            throw .file(.unwritable)
        }
    }

    /// Stores the owner's pause (`guard.pause`): every host observes while
    /// `window` is open. Recorded as a loosening.
    public func savePause(_ window: GuardWindow, by authority: borrowing ChangeAuthority) throws {
        let setting = MachineConfigJSON.Setting(
            keyPath: Self.pauseKeyPath, describe: Self.describePause, direction: { _, _ in .loosening })
        try MachineConfigJSON.set(window.json, for: setting, in: configFile, by: authority)
    }

    /// Ends the pause now (`rv pause --end`): a tightening, needing no owner.
    public func clearPause() throws {
        let setting = MachineConfigJSON.Setting(
            keyPath: Self.pauseKeyPath, describe: Self.describePause, direction: { _, _ in .tightening })
        try MachineConfigJSON.set(nil, for: setting, in: configFile, by: .notAsked)
    }

    /// `rv observe on` (`since` set) or `rv observe off` (nil): every hook
    /// call runs and stops are logged as would-stops
    /// (`GuardConfig.observesAll`). On is recorded as a loosening, behind
    /// the CLI's owner check, its time stamp too, so a refused `on` writes
    /// neither; off tightens and needs no owner.
    public func setObserveAll(
        since: Date?, by authority: borrowing ChangeAuthority
    ) throws(ObserveConfigWriteError) {
        let writes: [(keyPath: [String], value: JSONValue?, direction: ConfigChangeAudit.Direction)] = since.map {
            [(Self.observeSinceKeyPath, .string(Self.stamp($0)), .loosening),
             (Self.observeKeyPath, .string(GuardConfig.observeAllValue), .loosening)]
        } ?? [(Self.observeKeyPath, nil, .tightening), (Self.observeSinceKeyPath, nil, .tightening)]
        try write(writes, by: authority)
    }

    /// `rv auto on` (`since` set: `judge.mode` live) or `rv auto off`
    /// (nil: `judge.mode` off). The judge only raises a verdict, so on
    /// tightens; off is recorded as a loosening, behind the CLI's owner
    /// check. A flat `judge.mode` the owner wrote by hand stays: the nested
    /// key written here outranks it (`GuardConfig`).
    public func setAuto(since: Date?, by authority: borrowing ChangeAuthority) throws(ObserveConfigWriteError) {
        let writes: [(keyPath: [String], value: JSONValue?, direction: ConfigChangeAudit.Direction)] = since.map {
            [(Self.judgeSinceKeyPath, .string(Self.stamp($0)), .tightening),
             (Self.judgeModeKeyPath, .string(JudgeMode.live.rawValue), .tightening)]
        } ?? [(Self.judgeModeKeyPath, .string(JudgeMode.off.rawValue), .loosening),
              (Self.judgeSinceKeyPath, nil, .loosening)]
        try write(writes, by: authority)
    }

    /// The nested `judge.mode` and `judge.since` as stored now (nil when
    /// missing), so `rv auto on` can put them back when the judge does not
    /// answer.
    public func autoSnapshot() -> AutoSnapshot {
        let judge = MachineConfigJSON.load(from: configFile)["judge"]
        return AutoSnapshot(mode: judge?["mode"], since: judge?[GuardConfig.judgeSinceKey])
    }

    /// Puts back what `autoSnapshot` read. Recorded as a loosening: it
    /// undoes an `rv auto on` that never took.
    public func restoreAuto(
        _ snapshot: AutoSnapshot, by authority: borrowing ChangeAuthority
    ) throws(ObserveConfigWriteError) {
        try write(
            [(Self.judgeModeKeyPath, snapshot.mode, .loosening),
             (Self.judgeSinceKeyPath, snapshot.since, .loosening)],
            by: authority)
    }

    /// `rv analytics off|on`: `analytics.enabled` in config.json. On also
    /// removes the flat `analytics.enabled: false` an owner may have
    /// written by hand, since an off in either form wins. On is recorded as
    /// a loosening, so it takes the owner's word; off needs none.
    public func setAnalytics(
        enabled: Bool, by authority: borrowing ChangeAuthority
    ) throws(ObserveConfigWriteError) {
        let describe: @Sendable (JSONValue?) -> String = { value in
            value?.bool.map { $0 ? "on" : "off" } ?? ConfigChangeAudit.unset
        }
        let direction: ConfigChangeAudit.Direction = enabled ? .loosening : .tightening
        var writes: [(keyPath: [String], value: JSONValue?)] = [(["analytics", "enabled"], .bool(enabled))]
        if enabled { writes.append((["analytics.enabled"], nil)) }
        for write in writes {
            let setting = MachineConfigJSON.Setting(
                keyPath: write.keyPath, describe: describe, direction: { _, _ in direction })
            do {
                try MachineConfigJSON.set(write.value, for: setting, in: configFile, by: authority)
            } catch OwnerConfigWriteError.unreadable {
                throw .unreadable
            } catch let unrecorded as ConfigChangeUnrecorded {
                throw .unrecorded(unrecorded)
            } catch {
                throw .unwritable
            }
        }
    }

    private func write(
        _ writes: [(keyPath: [String], value: JSONValue?, direction: ConfigChangeAudit.Direction)],
        by authority: borrowing ChangeAuthority
    ) throws(ObserveConfigWriteError) {
        for write in writes {
            let direction = write.direction
            let setting = MachineConfigJSON.Setting(
                keyPath: write.keyPath, describe: Self.describe, direction: { _, _ in direction })
            do {
                try MachineConfigJSON.set(write.value, for: setting, in: configFile, by: authority)
            } catch OwnerConfigWriteError.unreadable {
                throw .unreadable
            } catch let unrecorded as ConfigChangeUnrecorded {
                throw .unrecorded(unrecorded)
            } catch {
                throw .unwritable
            }
        }
    }

    private static let judgeModeKeyPath = ["judge", "mode"]
    private static let judgeSinceKeyPath = ["judge", GuardConfig.judgeSinceKey]

    private static let observeKeyPath = ["guard", "observe"]
    private static let observeSinceKeyPath = ["guard", GuardConfig.observeSinceKey]

    private static func temporaryBlockKeyPath(_ host: HookHost) -> [String] {
        ["guard", "temporary_blocks", host.rawValue]
    }

    private static let pauseKeyPath = ["guard", "pause"]

    private static func describeTimedWatch(_ value: JSONValue?) -> String {
        guard let window = GuardWindow(json: value) else { return ConfigChangeAudit.unset }
        return "watching until \(Self.stamp(window.until))"
    }

    private static func describeTemporaryBlock(_ value: JSONValue?) -> String {
        guard let window = GuardWindow(json: value) else { return ConfigChangeAudit.unset }
        return "block until \(Self.stamp(window.until))"
    }

    private static func describePause(_ value: JSONValue?) -> String {
        guard let window = GuardWindow(json: value) else { return ConfigChangeAudit.unset }
        return "paused until \(Self.stamp(window.until))"
    }

    private static func stamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// Drops the machine-wide stored watch posture: a `guard.mode` of
    /// observe, nested or flat. `guard.hosts` entries (an agent the owner
    /// set to watch with `rv hooks`), `off` entries, `guard.pause` and every other key
    /// are kept. Each removal records `config.changed` as a tightening.
    /// Returns true when something was removed. A file `readGuardConfig`
    /// cannot read is left alone (`OwnerConfigWriteError.unreadable`).
    public func retireObserve() throws -> Bool {
        guard var config = readGuardConfig() else { throw OwnerConfigWriteError.unreadable }
        var removed = false
        // The nested key outranks the flat one, so a flat observe under a
        // nested observe shows only once the nested one is gone.
        for _ in 0..<2 where config.mode == .observe {
            let nested = MachineConfigJSON.load(from: configFile)["guard"]?["mode"]?.string
            let keyPath = nested?.isEmpty == false ? ["guard", "mode"] : ["guard.mode"]
            let setting = MachineConfigJSON.Setting(
                keyPath: keyPath, describe: Self.describe, direction: { _, _ in .tightening })
            try MachineConfigJSON.set(nil, for: setting, in: configFile, by: .notAsked)
            removed = true
            guard let reread = readGuardConfig() else { throw OwnerConfigWriteError.unreadable }
            config = reread
        }
        // Per-agent watch came back as `rv hooks <agent> watch` (Chris,
        // 2026-12-21): a `guard.hosts.<host>: observe` entry is the owner's
        // choice now and is kept.
        return removed
    }

    /// A stored mode as the audit trail reads it: its string, else `unset`.
    private static func describe(_ value: JSONValue?) -> String {
        value?.string ?? ConfigChangeAudit.unset
    }

    /// `block` is the tightest mode; otherwise only a move away from a
    /// stored mode that `isLooser` than the new one tightens. A missing or
    /// unknown entry follows `guard.mode`, which can be anything.
    static func direction(from prior: String, to mode: HostMode) -> ConfigChangeAudit.Direction {
        if mode == .block { return .tightening }
        return HostMode(rawValue: prior)?.isLooser(than: mode) == true ? .tightening : .loosening
    }
}

/// `judge.mode` and `judge.since` as `config.json` stored them.
public struct AutoSnapshot: Sendable, Equatable {
    public var mode: JSONValue?
    public var since: JSONValue?
}

/// Why `HostModeStore.setObserveAll` or `setAuto` wrote nothing (or not
/// all of it).
public enum ObserveConfigWriteError: Error, Sendable {
    /// config.json is one rv will not rewrite (`OwnerConfigWriteError.unreadable`).
    case unreadable
    /// The change could not be recorded in the audit chain, so it was not made.
    case unrecorded(ConfigChangeUnrecorded)
    /// The file could not be written.
    case unwritable
}
