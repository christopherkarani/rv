import Foundation
import RVFileStore

/// When each kept key last got another value: `~/.config/rv/key-swaps.json`
/// (0600), names and times, never a value. The value itself is in the
/// Keychain, where a change shows nowhere; a running `rv mcp serve` reads
/// this to know that a server holding the old one has to start again.
public enum KeySwaps {
    public static let fileName = "key-swaps.json"
    static let maximumBytes = 64 * 1024

    public static func load(configDirectory: URL) -> [String: String] {
        guard case .success(let data?) = OwnerOnlyFile.read(
            configDirectory.appendingPathComponent(fileName, isDirectory: false), maximumBytes: maximumBytes)
        else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    /// `name` holds a new value from `now` on. Best effort: without it a
    /// running server keeps the old value until it next starts.
    @discardableResult
    public static func note(_ name: String, configDirectory: URL, now: Date = Date()) -> Bool {
        var swaps = load(configDirectory: configDirectory)
        swaps[name] = String(now.timeIntervalSince1970)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(swaps) else { return false }
        return OwnerOnlyFile.write(data, to: configDirectory.appendingPathComponent(fileName, isDirectory: false))
    }
}
