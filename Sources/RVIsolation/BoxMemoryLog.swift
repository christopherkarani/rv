/// What a box's guest programs hold, logged once a minute while the box is
/// awake (19 Dec 2026, "Lighter rv boxes" item 5): program memory (anon)
/// apart from file cache, so the default VM allowance can be set from a
/// day of real use instead of a guess. Linux fills spare memory with file
/// cache, which the guest gives up under pressure; anon it cannot.
///
/// Owner-only, beside the box disks' root (``fileName``), at most
/// ``maxBytes`` (then the old half goes). Lines hold numbers, the agents'
/// launcher names and the project's last path component, nothing else.
///
/// Compiled into two modules like `BoxProjectVM.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxMemoryLog.swift` is a
/// symlink to this file. Keep it pure: no imports, no I/O, no clock reads.

/// One reading of the guest's programs (their container's cgroup).
package struct BoxGuestUsage: Equatable, Sendable {
    package var anonBytes: UInt64
    package var fileBytes: UInt64
    package var usageBytes: UInt64
    package var limitBytes: UInt64
    package var inactiveFileBytes: UInt64
    package var slabBytes: UInt64
    /// File pages read back after being dropped: cache pressure.
    package var refaultFile: UInt64
    /// Total CPU time used, microseconds.
    package var cpuMicros: UInt64

    package init(
        anonBytes: UInt64, fileBytes: UInt64, usageBytes: UInt64, limitBytes: UInt64, inactiveFileBytes: UInt64,
        slabBytes: UInt64, refaultFile: UInt64, cpuMicros: UInt64
    ) {
        self.anonBytes = anonBytes
        self.fileBytes = fileBytes
        self.usageBytes = usageBytes
        self.limitBytes = limitBytes
        self.inactiveFileBytes = inactiveFileBytes
        self.slabBytes = slabBytes
        self.refaultFile = refaultFile
        self.cpuMicros = cpuMicros
    }
}

/// One line of the log.
package struct BoxMemoryRow: Codable, Equatable, Sendable {
    package var schema = 1
    /// Seconds since 1970.
    package var at: Double
    /// The project folder's last path component.
    package var box: String
    /// The agents in the box now, by launcher name, sorted.
    package var agents: [String]
    /// The VM's allowance, MiB.
    package var vmMiB: Int
    /// Minutes since the VM booted.
    package var upMinutes: Int
    package var anonMiB: Int
    package var fileMiB: Int
    package var usageMiB: Int
    package var inactiveFileMiB: Int
    package var slabMiB: Int
    package var refaultFile: UInt64
    /// The box's highest anon so far this boot.
    package var peakAnonMiB: Int
    /// The guest programs' cgroup limit; absent in rows from before 23 Dec.
    package var limitMiB: Int?

    enum CodingKeys: String, CodingKey {
        case schema, at, box, agents
        case vmMiB = "vm_mib"
        case upMinutes = "up_min"
        case anonMiB = "anon_mib"
        case fileMiB = "file_mib"
        case usageMiB = "usage_mib"
        case inactiveFileMiB = "inactive_file_mib"
        case slabMiB = "slab_mib"
        case refaultFile = "refault_file"
        case peakAnonMiB = "peak_anon_mib"
        case limitMiB = "limit_mib"
    }
}

package enum BoxMemoryLog {
    package static let fileName = "box-memory.jsonl"
    /// Past this the log keeps its newer half.
    package static let maxBytes = 4 * 1024 * 1024

    package static func row(
        _ usage: BoxGuestUsage, at: Double, project: String, agents: [String], vmMiB: Int, upSeconds: Double,
        peakAnonBytes: UInt64
    ) -> BoxMemoryRow {
        BoxMemoryRow(
            at: at, box: boxName(project), agents: agents.filter(isLauncherName).sorted(), vmMiB: vmMiB,
            upMinutes: max(0, Int(upSeconds / 60)), anonMiB: mib(usage.anonBytes), fileMiB: mib(usage.fileBytes),
            usageMiB: mib(usage.usageBytes), inactiveFileMiB: mib(usage.inactiveFileBytes),
            slabMiB: mib(usage.slabBytes), refaultFile: usage.refaultFile, peakAnonMiB: mib(peakAnonBytes),
            limitMiB: usage.limitBytes > 0 && usage.limitBytes < UInt64(Int.max) ? mib(usage.limitBytes) : nil)
    }

    /// The last path component, printable ASCII only, at most 64 bytes.
    package static func boxName(_ project: String) -> String {
        let last = project.split(separator: "/").last.map(String.init) ?? ""
        let kept = last.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7f && $0 != "\"" && $0 != "\\" }
        return String(String.UnicodeScalarView(kept).prefix(64))
    }

    private static func isLauncherName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 32
            && name.unicodeScalars.allSatisfy { scalar in
                (0x61...0x7a).contains(scalar.value) || (0x30...0x39).contains(scalar.value) || scalar == "-"
            }
    }

    private static func mib(_ bytes: UInt64) -> Int { Int(bytes / 1_048_576) }
}
