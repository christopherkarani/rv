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
    /// What would get the micro-VM, when something would.
    package var fix: String?

    package init(microVM: Bool, line: String, reason: String = "", fix: String? = nil) {
        self.microVM = microVM
        self.line = line
        self.reason = reason
        self.fix = fix
    }
}

package enum BoxAgentPreflight {
    /// The oldest macOS the Linux micro-VM runs on (`BoxPreflight`).
    package static var minimumMacOS: Int { BoxPreflight.minimumMacOS }

    /// Files counted before the tree size is taken as large enough to say.
    static let treeFileCap = 200_000

    package static func check(
        project: String, configDirectory: URL, helperInstalled: Bool, agent: String
    ) -> BoxAgentPreflightResult {
        result(BoxPreflight.verdict(
            facts(project: project, configDirectory: configDirectory, helperInstalled: helperInstalled), agent: agent))
    }

    static func result(_ verdict: BoxPreflightVerdict) -> BoxAgentPreflightResult {
        BoxAgentPreflightResult(microVM: verdict.wall == .linuxVM, line: verdict.line, reason: verdict.reason, fix: verdict.fix)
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
        let host = BoxPreflightFacts.Host.linux(LinuxBoxBlock(LinuxHostProbe.facts(.live())))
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

    /// Bytes the box copies of `project` (``BoxCopySize``: links not
    /// followed, build folders and caches left out), counted up to
    /// `treeFileCap` names.
    static func treeBytes(_ project: String) -> UInt64 {
        BoxCopySize.measure(project, maxNames: treeFileCap).bytes
    }
}
