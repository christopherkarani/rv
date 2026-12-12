import Foundation

/// The newest OpenCode run in a Linux box, as `rv opencode` prints it on
/// the way home. rv's plugin writes receipts on the box's project disk
/// (`BoxOpenCodeHome.guestReceipts`); the Mac reads a three-line summary of
/// the newest one through the holder (``BoxTurnVerb/runs``):
///
///     start <TAB> {"type":"start",...,"time":"2026-12-11T10:00:00.000Z"}
///     turns <TAB> 5
///     usage <TAB> {"type":"usage","model":"anthropic/claude-sonnet-4.5","cost":0.41,"tokens":{...}}
///
/// The guest user writes those files, so every field is read as untrusted:
/// numbers must be finite and non-negative, the model name is cut to a
/// plain spelling, and anything else is left out.
package struct OpenCodeRunReceipt: Equatable, Sendable {
    package var startedAt: Date?
    package var turns: Int?
    package var cost: Double?
    package var tokens: Int?
    package var model: String?

    package init(startedAt: Date? = nil, turns: Int? = nil, cost: Double? = nil, tokens: Int? = nil, model: String? = nil) {
        self.startedAt = startedAt
        self.turns = turns
        self.cost = cost
        self.tokens = tokens
        self.model = model
    }

    /// The summary in `stdout`, or nil when it names no run.
    package static func parse(_ stdout: String) -> OpenCodeRunReceipt? {
        var receipt = OpenCodeRunReceipt()
        var sawStart = false
        for line in stdout.split(separator: "\n").prefix(8) {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let value = String(parts[1])
            switch parts[0] {
            case "start":
                guard let row = object(value), row["type"] as? String == "start" else { continue }
                sawStart = true
                receipt.startedAt = (row["time"] as? String).flatMap(date)
            case "turns":
                if let count = Int(value.trimmingCharacters(in: .whitespaces)), count >= 0, count < 1_000_000 {
                    receipt.turns = count
                }
            case "usage":
                guard let row = object(value), row["type"] as? String == "usage" else { continue }
                receipt.cost = number(row["cost"])
                receipt.tokens = tokenTotal(row["tokens"])
                receipt.model = (row["model"] as? String).flatMap(modelName)
            default:
                continue
            }
        }
        return sawStart ? receipt : nil
    }

    /// Whether the receipt is this launch's, not an older run's: it began
    /// no earlier than two minutes before the launch (the guest clock is
    /// set from the Mac's at boot).
    package func isFrom(launchAt launch: Date) -> Bool {
        guard let startedAt else { return false }
        return startedAt >= launch.addingTimeInterval(-120)
    }

    private static func object(_ text: String) -> [String: Any]? {
        guard text.utf8.count <= 4096, let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite && double >= 0 && double < 1e9 ? double : nil
    }

    /// OpenCode's own total: input, output, reasoning and cache.
    private static func tokenTotal(_ value: Any?) -> Int? {
        guard let tokens = value as? [String: Any] else { return nil }
        let cache = tokens["cache"] as? [String: Any] ?? [:]
        let parts = [tokens["input"], tokens["output"], tokens["reasoning"], cache["read"], cache["write"]].map(number)
        guard parts.contains(where: { $0 != nil }) else { return nil }
        let sum = parts.reduce(0) { $0 + ($1 ?? 0) }
        return sum < 1e12 ? Int(sum) : nil
    }

    /// `anthropic/claude-sonnet-4.5` reads `claude-sonnet-4.5`; letters,
    /// digits and `.-_:@` only, at most 64.
    static func modelName(_ raw: String) -> String? {
        let id = raw.split(separator: "/").last.map(String.init) ?? raw
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:@"))
        guard id.isEmpty == false, id.count <= 64, id.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) })
        else { return nil }
        return id
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
