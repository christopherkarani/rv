#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The preflight (plan 1.8) as `rv claude`, `rv codex` and `rv agy` read
/// it: the machine's facts, gathered here, and the one line to print.
/// `BoxPreflight` stays the pure decision.
package struct BoxAgentPreflightResult: Equatable, Sendable {
    /// The Linux micro-VM can take this launch.
    package var microVM: Bool
    package var line: String
    /// Why this wall, in plain words (`BoxPreflightVerdict.reason`).
    package var reason: String

    package init(microVM: Bool, line: String, reason: String = "") {
        self.microVM = microVM
        self.line = line
        self.reason = reason
    }
}

package enum BoxAgentPreflight {
    /// Files counted before the tree size is taken as large enough to say.
    static let treeFileCap = 200_000

    package static func check(
        project: String, configDirectory: URL, helperInstalled: Bool, agent: String
    ) -> BoxAgentPreflightResult {
        result(BoxPreflight.verdict(
            facts(project: project, configDirectory: configDirectory, helperInstalled: helperInstalled), agent: agent))
    }

    static func result(_ verdict: BoxPreflightVerdict) -> BoxAgentPreflightResult {
        BoxAgentPreflightResult(microVM: verdict.wall == .linuxVM, line: verdict.line, reason: verdict.reason)
    }

    /// Mac-only projects are not judged here: `MacOnlyProject` and the
    /// wall choice say why the cage is taken, so markers stay empty. The
    /// image's download size is the runner's to know; 0 here.
    static func facts(project: String, configDirectory: URL, helperInstalled: Bool) -> BoxPreflightFacts {
        #if os(macOS)
        #if arch(arm64)
        let host = BoxPreflightFacts.Host.macOS(major: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, appleSilicon: true)
        #else
        let host = BoxPreflightFacts.Host.macOS(major: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, appleSilicon: false)
        #endif
        #else
        let host = BoxPreflightFacts.Host.linux(kvm: access("/dev/kvm", R_OK | W_OK) == 0)
        #endif
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: configDirectory.deletingLastPathComponent().path))?[
            .systemFreeSize] as? NSNumber
        let stateRoot = configDirectory.appendingPathComponent("microvm", isDirectory: true).path
        let seeded = BoxProjectIdentity.id(forCanonicalProject: project).map {
            FileManager.default.fileExists(atPath: BoxProjectVMLayout(stateRoot: stateRoot, project: $0).projectDisk)
        } ?? false
        return BoxPreflightFacts(
            host: host, helperInstalled: helperInstalled,
            physicalMemoryMiB: Int(ProcessInfo.processInfo.physicalMemory >> 20),
            freeDiskBytes: free?.uint64Value ?? 0,
            projectTreeBytes: seeded ? 0 : treeBytes(project),
            projectSeeded: seeded, imageDownloadBytes: 0, macOnlyMarkers: [])
    }

    /// Bytes of regular files under `project`, links not followed, counted
    /// up to `treeFileCap` files.
    static func treeBytes(_ project: String) -> UInt64 {
        guard let walker = FileManager.default.enumerator(
            at: URL(fileURLWithPath: project, isDirectory: true),
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [])
        else { return 0 }
        var total: UInt64 = 0
        var count = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                values.isRegularFile == true
            else { continue }
            total += UInt64(max(values.fileSize ?? 0, 0))
            count += 1
            if count >= treeFileCap { break }
        }
        return total
    }
}
