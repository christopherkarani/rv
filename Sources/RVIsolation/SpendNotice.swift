#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// The Mac notification at 80% of today's budget and at the line (choice
/// 8): once each per day, however many boxes ask. A day's claim is a file
/// created with O_EXCL beside budget.json, so two boxes can't both post.
public enum SpendNotice {
    /// The words for `verdict`, or nil when there is nothing to say.
    public static func text(_ verdict: SpendBudgetVerdict, estimate: Bool) -> String? {
        let approx = estimate ? "≈ " : ""
        switch verdict {
        case .noBudget, .under:
            return nil
        case .warned(let spent, let limit):
            return "Your agents have used \(spent.percent(of: limit) ?? 80)% of today's budget (\(approx)\(spent.display) of \(limit.displayShort))."
        case .spent(let spent, let limit):
            return "Today's budget is spent (\(approx)\(spent.display) of \(limit.displayShort)). Agents' next model calls stop. "
                + "Raise it in your terminal: rv budget +10 today"
        }
    }

    /// True the first time this day's level is claimed; older claims go.
    static func claim(_ verdict: SpendBudgetVerdict, day: SpendDay, configDirectory: URL) -> Bool {
        let level: String
        switch verdict {
        case .noBudget, .under: return false
        case .warned: level = "warned"
        case .spent: level = "spent"
        }
        let prefix = "budget-notice-"
        let name = "\(prefix)\(day.key)-\(level)"
        let fd = open(configDirectory.appendingPathComponent(name).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        close(fd)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: configDirectory.path)) ?? [] // swallow: old claims stay, harmless
        for old in names where old.hasPrefix(prefix) && old.hasPrefix(prefix + day.key) == false {
            unlink(configDirectory.appendingPathComponent(old).path)
        }
        return true
    }

    /// macOS: a Notification Center banner through `osascript`, the text
    /// passed as an argument. Elsewhere nothing.
    public static func post(_ text: String) {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"rv\"", "-e", "end run", text]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run() // swallow: a banner that can't show changes nothing
        #endif
    }
}
