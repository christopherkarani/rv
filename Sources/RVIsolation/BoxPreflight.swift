import Foundation
import RVDomain

/// The stable VM name for a project (plan piece 1.6: one VM per project).
/// Derived from the canonical project path, so every agent started in the
/// same project finds the same VM and the same disks.
package enum BoxProjectIdentity {
    package static func id(forCanonicalProject path: String) -> BoxProjectID? {
        let digest = RVDigest.sha256Hex(Array("rv.box.project.v1\u{0}\(path)".utf8))
        // 32 hex digits (128 bits) keep state paths short; sha256Hex output
        // always satisfies BoxProjectID's form, so this is never nil.
        return BoxProjectID(String(digest.prefix(32)))
    }
}

/// What the preflight reads from the machine and the project. The caller
/// gathers it; ``BoxPreflight`` decides.
struct BoxPreflightFacts: Equatable, Sendable {
    enum Host: Equatable, Sendable {
        case macOS(major: Int, appleSilicon: Bool)
        /// Nil when the machine can run the VM.
        case linux(LinuxBoxBlock?)
    }

    var host: Host
    /// Whether the VM helper (`rv-microvm`) sits next to rv.
    var helperInstalled: Bool
    var physicalMemoryMiB: Int
    var freeDiskBytes: UInt64
    /// Size of the project tree that would be copied onto the VM disk.
    var projectTreeBytes: UInt64
    /// Whether this project's VM disks already exist (not a first start).
    var projectSeeded: Bool
    /// Bytes still to download for the agent image; 0 when cached.
    var imageDownloadBytes: UInt64
    /// Names in the project that only build on macOS (`App.xcodeproj`,
    /// `App.xcworkspace`), as the caller found them.
    var macOnlyMarkers: [String]
}

/// The one line rv prints before the first boxed start (plan piece 1.8):
/// which wall, why, and the disk and memory it needs. When the project
/// can't be boxed yet, the agent runs on the lean defaults and the line
/// says so.
struct BoxPreflightVerdict: Equatable, Sendable {
    enum Wall: Equatable, Sendable {
        case linuxVM
        case lean
    }

    var wall: Wall
    /// Why this wall, in plain words.
    var reason: String
    /// What would get the VM, when something would.
    var fix: String?
    /// Disk the start needs (copy, disk metadata, image download).
    var diskBytes: UInt64
    var memoryMiB: Int
    /// What rv prints.
    var line: String
}

enum BoxPreflight {
    /// Memory the Mac keeps for itself on top of the VM.
    static let hostHeadroomMiB = 2048
    static let minimumMacOS = 26

    static func verdict(
        _ facts: BoxPreflightFacts, agent: String, size: BoxVMSize = .standard
    ) -> BoxPreflightVerdict {
        let disk = (facts.projectSeeded ? 0 : BoxDiskSizing.firstStartBytes(treeBytes: facts.projectTreeBytes))
            + facts.imageDownloadBytes
        func lean(_ reason: String, fix: String? = nil) -> BoxPreflightVerdict {
            BoxPreflightVerdict(
                wall: .lean, reason: reason, fix: fix, diskBytes: 0, memoryMiB: 0,
                line: "box: lean defaults · \(reason) · \(agent) runs unboxed with rv's lean stop list")
        }
        switch facts.host {
        case .macOS(let major, let appleSilicon):
            guard appleSilicon else { return lean("the micro-VM needs Apple silicon") }
            guard major >= minimumMacOS else { return lean("the micro-VM needs macOS \(minimumMacOS) or later") }
        case .linux(let block):
            if let block { return lean(block.reason, fix: block.fix) }
        }
        guard facts.helperInstalled else { return lean("rv-microvm is not installed next to rv") }
        if let marker = facts.macOnlyMarkers.sorted().first {
            return lean("\(marker) needs macOS and the micro-VM runs Linux")
        }
        guard facts.physicalMemoryMiB >= size.memoryMiB + hostHeadroomMiB else {
            return lean(
                "the box needs \(memory(size.memoryMiB)) of memory and this machine has \(memory(facts.physicalMemoryMiB))",
                fix: "use a machine with at least \(memory(size.memoryMiB + hostHeadroomMiB))")
        }
        guard facts.freeDiskBytes >= disk else {
            return lean(
                "the box needs \(bytes(disk)) free disk and \(bytes(facts.freeDiskBytes)) is free",
                fix: "free some space, then start it again")
        }
        var parts = ["box: Linux micro-VM", "your folder stays untouched until you keep changes"]
        var needs = "needs \(memory(size.memoryMiB)) memory, \(size.cpus) CPUs"
        if disk > 0 { needs += " and \(bytes(disk)) disk" }
        parts.append(needs)
        if facts.imageDownloadBytes > 0 {
            parts.append("first start downloads the agent image (\(bytes(facts.imageDownloadBytes)))")
        } else if !facts.projectSeeded {
            parts.append("first start copies the project (\(bytes(facts.projectTreeBytes)))")
        }
        return BoxPreflightVerdict(
            wall: .linuxVM, reason: "this project builds on Linux", diskBytes: disk,
            memoryMiB: size.memoryMiB, line: parts.joined(separator: " · "))
    }

    /// Decimal units, one decimal under 10: `950 MB`, `1.2 GB`, `34 GB`.
    static func bytes(_ value: UInt64) -> String {
        let units: [(UInt64, String)] = [(1_000_000_000_000, "TB"), (1_000_000_000, "GB"), (1_000_000, "MB"), (1_000, "KB")]
        for (scale, unit) in units where value >= scale {
            let amount = Double(value) / Double(scale)
            return amount < 10 ? "\(String(format: "%.1f", amount)) \(unit)" : "\(Int(amount.rounded())) \(unit)"
        }
        return "\(value) B"
    }

    static func memory(_ mib: Int) -> String {
        mib % 1024 == 0 ? "\(mib / 1024) GB" : "\(mib) MB"
    }
}
