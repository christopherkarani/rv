#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVHooks

/// rv's code review in boxes (`rv review on`, first slice, 20 Dec 2026):
/// when a boxed Claude says its code is finished, a fresh read-only Opus
/// 5.5 session reviews the whole change and its findings go back to the
/// same Claude once, before it stops.
///
/// The review itself is a script (`rv-review.py` in RVHooks) that rv puts
/// into the micro-VM's `/.rv`, so the agent it reviews cannot change it: a
/// read-only share on the Mac, a file only root can change on Linux
/// (`FirecrackerBox.bringReview`). Box Claude's settings run it from a Stop
/// and a SessionStart hook while review is on. Only a micro-VM has `/.rv`;
/// a cage launch gets no review hooks.
public enum BoxCodeReview {
    /// The project's review rules, beside `.rv/policy.toml`.
    public static let rulesFile = ".rv/review.md"
    /// The script's name in the tools share and its path in the guest.
    static let scriptName = "rv-review"
    static let guestPath = "/.rv/rv-review"
    /// The review runs for up to 8 minutes inside the hook; the hook's own
    /// limit leaves room for the snapshot around it.
    static let stopTimeout = 600
    static let startTimeout = 60

    static func hookCommand(_ verb: String) -> String {
        "[ ! -x \(guestPath) ] || \(guestPath) \(verb)"
    }

    static var stopHookCommand: String { hookCommand("stop") }
    static var startHookCommand: String { hookCommand("start") }

    /// This machine's review setting: `<config>/review.json`, `{"on": true}`.
    /// Off when the file is missing or unreadable.
    public static func settingFile(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent("review.json")
    }

    struct Setting: Codable, Equatable, Sendable {
        var on: Bool
    }

    public static func isOn(configDirectory: URL) -> Bool {
        guard let data = BoxHomeStaging.readRegularFile(
            settingFile(configDirectory: configDirectory).path, relative: "review.json"),
            let setting = try? JSONDecoder().decode(Setting.self, from: data)
        else { return false }
        return setting.on
    }

    /// Turns review on or off for every box on this machine.
    public static func set(_ on: Bool, configDirectory: URL) throws {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        var data = try JSONEncoder().encode(Setting(on: on))
        data.append(UInt8(ascii: "\n"))
        try data.write(to: settingFile(configDirectory: configDirectory), options: .atomic)
    }

    /// Copies the script into the micro-VM's tools share
    /// (`<stateRoot>/guest/rv-review`, 0755) unless the same bytes are
    /// already there. False when it could not be written: the hooks then
    /// find no script and stay quiet.
    @discardableResult
    package static func installScript(stateRoot: String, bytes: [UInt8] = BoxReviewScript.bytes) -> Bool {
        let folder = "\(stateRoot)/guest"
        let target = "\(folder)/\(scriptName)"
        let data = Data(bytes)
        if BoxHomeStaging.readRegularFile(target, relative: scriptName) == data, access(target, X_OK) == 0 {
            return true
        }
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let staged = "\(folder)/.\(scriptName).\(UUID().uuidString)"
            unlink(staged)
            try data.write(to: URL(fileURLWithPath: staged))
            guard chmod(staged, 0o755) == 0, rename(staged, target) == 0 else {
                unlink(staged)
                return false
            }
            return true
        } catch {
            return false
        }
    }
}
