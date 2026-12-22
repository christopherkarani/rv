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

    /// Runs `body`, naming its failure.
    static func naming<T, E: Error>(_ body: () throws(E) -> T) throws(ProtectionWriteError) -> T {
        do {
            return try body()
        } catch let refusal as ConfigChangeUnrecorded {
            throw .unrecorded(refusal)
        } catch {
            throw .unwritable
        }
    }
}

/// `guard.packs_off` in `config.json`: packs the owner turned off for a
/// while (`rv protect docker off 1h`). `[packs]` keeps saying they are on,
/// so when a window closes the pack is back with nothing to write.
public struct PackPauseStore: Sendable {
    public var configDirectory: URL

    public init(home: HomeDirectory) {
        configDirectory = RVPolicyPaths.configDirectory(home: home)
    }

    /// Turns `packs` off while `window` is open. A loosening: the caller
    /// binds the owner check to `ConfigChangeAudit.authorization` first.
    public func save(_ window: GuardWindow, for packs: [PackID]) throws(ProtectionWriteError) {
        for pack in packs { try write(window.json, for: pack, direction: .loosening) }
    }

    /// Ends the windows of `packs` now. Only ever tightens, so it needs no
    /// owner. Writes nothing when none of them has one.
    public func clear(_ packs: some Sequence<PackID>) throws(ProtectionWriteError) {
        let stored = GuardConfig.read(configDirectory: configDirectory).packsOff
        for pack in packs.sorted(by: { $0.rawValue < $1.rawValue }) where stored[pack] != nil {
            try write(nil, for: pack, direction: .tightening)
        }
    }

    private func write(_ value: JSONValue?, for pack: PackID, direction: ConfigChangeAudit.Direction) throws(ProtectionWriteError) {
        let setting = MachineConfigJSON.Setting(
            keyPath: ["guard", GuardConfig.packsOffKey, pack.rawValue], describe: Self.describe,
            direction: { _, _ in direction })
        let file = HostModeStore(configDirectory: configDirectory).configFile
        try ProtectionWriteError.naming { try MachineConfigJSON.set(value, for: setting, in: file) }
    }

    @Sendable private static func describe(_ value: JSONValue?) -> String {
        guard let window = GuardWindow(json: value) else { return ConfigChangeAudit.unset }
        return "off until \(ISO8601DateFormatter().string(from: window.until))"
    }
}
