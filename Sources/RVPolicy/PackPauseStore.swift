import Foundation
import RVDomain
import RVHistory

/// Why a change `rv protect` makes to what stops was not saved. Nothing
/// changed in either case.
public enum ProtectionWriteError: Error, Equatable {
    /// The config-change log refused the row, so the change was not made.
    case unrecorded(ConfigChangeUnrecorded)
    /// The file can't be read or written.
    case unwritable
}

/// `guard.packs_off` in `config.json`: packs the owner turned off for a
/// while (`rv protect docker off 1h`). `[packs]` keeps saying they are on,
/// so when a window closes the pack is back with nothing to write.
public struct PackPauseStore: Sendable {
    public var configDirectory: URL

    public init(home: HomeDirectory) {
        configDirectory = RVPolicyPaths.configDirectory(home: home)
    }

    /// Turns `packs` off while `window` is open. A loosening, so it takes
    /// the owner's word.
    public func save(
        _ window: GuardWindow, for packs: [PackID], by authority: borrowing ChangeAuthority
    ) throws(ProtectionWriteError) {
        for pack in packs { try write(window.json, for: pack, direction: .loosening, by: authority) }
    }

    /// Ends the windows of `packs` now. Only ever tightens, so it needs no
    /// owner. Writes nothing when none of them has one.
    public func clear(_ packs: some Sequence<PackID>) throws(ProtectionWriteError) {
        let stored = GuardConfig.read(configDirectory: configDirectory).packsOff
        for pack in packs.sorted(by: { $0.rawValue < $1.rawValue }) where stored[pack] != nil {
            try write(nil, for: pack, direction: .tightening, by: .notAsked)
        }
    }

    private func write(
        _ value: JSONValue?, for pack: PackID, direction: ConfigChangeAudit.Direction,
        by authority: borrowing ChangeAuthority
    ) throws(ProtectionWriteError) {
        let setting = MachineConfigJSON.Setting(
            keyPath: ["guard", GuardConfig.packsOffKey, pack.rawValue], describe: Self.describe,
            direction: { _, _ in direction })
        let file = HostModeStore(configDirectory: configDirectory).configFile
        do {
            try MachineConfigJSON.set(value, for: setting, in: file, by: authority)
        } catch let refusal as ConfigChangeUnrecorded {
            throw .unrecorded(refusal)
        } catch {
            throw .unwritable
        }
    }

    @Sendable private static func describe(_ value: JSONValue?) -> String {
        guard let window = GuardWindow(json: value) else { return ConfigChangeAudit.unset }
        return "off until \(ISO8601DateFormatter().string(from: window.until))"
    }
}
