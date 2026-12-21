import Foundation
import RVDomain

/// When rv last proved each agent's hook (`~/.config/rv/hook-proofs.json`).
/// A passed proof is kept out of the decision log on purpose, so doctor,
/// the keeper and `rv hooks` note it here. For display only: nothing
/// decides on it.
struct HookProofTimes {
    struct Entry: Codable, Equatable {
        var at: Date
        var stopped: Bool
    }

    static let fileName = "hook-proofs.json"
    let file: URL

    init(configDirectory: URL) {
        file = configDirectory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    func read() -> [HookHost: Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: file),
              let stored = try? decoder.decode([String: Entry].self, from: data)
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: stored.compactMap { key, entry in
            HookHost(rawValue: key).map { ($0, entry) }
        })
    }

    /// Adds these results to what is stored. A failed write is ignored:
    /// the board then says when it last heard from the agent instead.
    func record(_ results: [HookProofResult], at now: Date = Date()) {
        guard results.isEmpty == false else { return }
        var all = read()
        for result in results { all[result.host] = Entry(at: now, stopped: result.isProved) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let stored = Dictionary(uniqueKeysWithValues: all.map { ($0.key.rawValue, $0.value) })
        guard let data = try? encoder.encode(stored) else { return }
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
