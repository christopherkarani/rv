import RVMicroVMCore

/// The guest's memory and processor time from its own `/proc`. The whole VM
/// is the box, so there is no smaller group to ask about.
enum GuestUsage {
    /// Prints only the lines ``read(_:)`` wants.
    static let arguments = [
        "/bin/grep", "-hE",
        "^(MemTotal|MemFree|Cached|AnonPages|Slab|Inactive\\(file\\)):|^workingset_refault_file |^cpu ",
        "/proc/meminfo", "/proc/vmstat", "/proc/stat",
    ]

    /// Nil when a line is missing or makes no sense: the guest wrote it.
    static func read(_ text: String) -> BoxGuestUsage? {
        var values: [Substring: UInt64] = [:]
        var ticks: UInt64?
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let name = fields.first else { continue }
            if name == "cpu" {
                ticks = busyTicks(fields.dropFirst())
            } else if fields.count > 1, let value = UInt64(fields[1]) {
                values[name] = value
            }
        }
        func bytes(_ name: Substring) -> UInt64? {
            guard let kibibytes = values[name], kibibytes < 1 << 50 else { return nil }
            return kibibytes * 1024
        }
        guard let total = bytes("MemTotal:"), let free = bytes("MemFree:"), let cached = bytes("Cached:"),
            let anonymous = bytes("AnonPages:"), let slab = bytes("Slab:"), let inactive = bytes("Inactive(file):"),
            let refault = values["workingset_refault_file"], let ticks, ticks < 1 << 50, free <= total
        else { return nil }
        return BoxGuestUsage(
            anonBytes: anonymous, fileBytes: cached, usageBytes: total - free, limitBytes: total,
            inactiveFileBytes: inactive, slabBytes: slab, refaultFile: refault, cpuMicros: ticks * 10_000)
    }

    /// `user nice system idle iowait irq softirq steal …`, in hundredths of
    /// a second: all but the waiting and what the host took.
    private static func busyTicks(_ fields: ArraySlice<Substring>) -> UInt64? {
        let counts = fields.map { UInt64($0) }
        guard counts.count >= 7 else { return nil }
        var total: UInt64 = 0
        for index in [0, 1, 2, 5, 6] {
            guard let count = counts[index] else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(count)
            if overflow { return nil }
            total = sum
        }
        return total
    }
}
