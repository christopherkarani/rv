import Foundation
#if os(Linux)
import Glibc
#endif

/// Reads this machine into `LinuxHostFacts` for `LinuxWallChoice`. The
/// reads are injected (`Reads`), so the parsing is tested anywhere and
/// only `Reads.live` touches the machine:
///
/// - KVM: `/dev/kvm` opened read-write (what Firecracker needs);
/// - Firecracker: the first executable `firecracker` on PATH;
/// - Landlock and seccomp: `rv-isolation-exec --landlock-abi`, which
///   asks the kernel (`landlock_create_ruleset` with
///   `LANDLOCK_CREATE_RULESET_VERSION`); never inferred from `uname -r`;
/// - user namespaces: `user.max_user_namespaces`, Debian's
///   `kernel.unprivileged_userns_clone` and Ubuntu's
///   `kernel.apparmor_restrict_unprivileged_userns`.
public enum LinuxHostProbe {
    public struct Reads: Sendable {
        /// The contents of a small file (`/proc/sys/...`), or nil.
        public var file: @Sendable (String) -> String?
        /// What opening `/dev/kvm` read-write did.
        public var openKVM: @Sendable () -> LinuxHostFacts.KVM
        /// Whether a path is an executable file.
        public var isExecutable: @Sendable (String) -> Bool
        /// `rv-isolation-exec --landlock-abi`'s output, or nil when the
        /// helper is missing or failed.
        public var landlockReport: @Sendable () -> String?
        /// Whether a caged `/bin/true` with a connector ran (the
        /// connector's own check passed).
        public var connectorRuns: @Sendable () -> Bool
        public var path: String

        public init(
            file: @escaping @Sendable (String) -> String?,
            openKVM: @escaping @Sendable () -> LinuxHostFacts.KVM,
            isExecutable: @escaping @Sendable (String) -> Bool,
            landlockReport: @escaping @Sendable () -> String?,
            connectorRuns: @escaping @Sendable () -> Bool = { true },
            path: String
        ) {
            self.file = file
            self.openKVM = openKVM
            self.isExecutable = isExecutable
            self.landlockReport = landlockReport
            self.connectorRuns = connectorRuns
            self.path = path
        }
    }

    public static func facts(_ reads: Reads) -> LinuxHostFacts {
        let report = parseLandlockReport(reads.landlockReport())
        return LinuxHostFacts(
            kvm: reads.openKVM(),
            firecracker: firecracker(path: reads.path, isExecutable: reads.isExecutable),
            landlockABI: report?.abi,
            socketFilter: report?.socketFilter ?? false,
            // Only asked where the cage could otherwise run.
            connector: (report.map { $0.abi >= LinuxWallChoice.cageFloorABI && $0.socketFilter } ?? false)
                ? reads.connectorRuns() : false,
            kernelRelease: reads.file("/proc/sys/kernel/osrelease").map(trimmed).flatMap { $0.isEmpty ? nil : $0 },
            userNamespaces: userNamespaces(
                maxUserNamespaces: reads.file("/proc/sys/user/max_user_namespaces"),
                unprivilegedClone: reads.file("/proc/sys/kernel/unprivileged_userns_clone"),
                appArmorRestrict: reads.file("/proc/sys/kernel/apparmor_restrict_unprivileged_userns")
            )
        )
    }

    /// `"7"` or `"7 no-socket-filter"`, as the helper prints it. Nil for
    /// anything else: a probe that failed is not a kernel without Landlock.
    public static func parseLandlockReport(_ report: String?) -> (abi: Int, socketFilter: Bool)? {
        guard let report else { return nil }
        let words = trimmed(report).split(separator: " ").map(String.init)
        guard let first = words.first, first.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
            let abi = Int(first)
        else { return nil }
        switch words.count {
        case 1: return (abi, true)
        case 2 where words[1] == "no-socket-filter": return (abi, false)
        default: return nil
        }
    }

    public static func userNamespaces(
        maxUserNamespaces: String?, unprivilegedClone: String?, appArmorRestrict: String?
    ) -> LinuxHostFacts.UserNamespaces {
        if let text = maxUserNamespaces, Int(trimmed(text)) == 0 { return .disabled }
        if let text = unprivilegedClone, Int(trimmed(text)) == 0 { return .disabled }
        if let text = appArmorRestrict, Int(trimmed(text)) == 1 { return .restrictedByAppArmor }
        // A kernel without user namespaces has no max_user_namespaces.
        return maxUserNamespaces == nil ? .disabled : .available
    }

    public static func firecracker(path: String, isExecutable: (String) -> Bool) -> String? {
        for directory in path.split(separator: ":") where directory.hasPrefix("/") {
            let candidate = String(directory) + (directory.hasSuffix("/") ? "firecracker" : "/firecracker")
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

#if os(Linux)
extension LinuxHostProbe.Reads {
    /// This machine. `helper` is `rv-isolation-exec` beside rv, or nil.
    package static func live(
        helper: String? = SecretRunLauncher.path(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> LinuxHostProbe.Reads {
        LinuxHostProbe.Reads(
            file: { path in
                guard let data = FileManager.default.contents(atPath: path), data.count < 4096 else { return nil }
                return String(decoding: data, as: UTF8.self)
            },
            openKVM: {
                let descriptor = open("/dev/kvm", O_RDWR | O_CLOEXEC)
                if descriptor >= 0 {
                    close(descriptor)
                    return .usable
                }
                return errno == ENOENT || errno == ENXIO || errno == ENODEV ? .absent : .notPermitted
            },
            isExecutable: { path in
                var info = stat()
                return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
            },
            landlockReport: {
                guard let helper,
                    let outcome = BoundedProcess.run(
                        helper, ["--landlock-abi"], environment: [:], timeout: 10, workingDirectory: "/"),
                    outcome.status == 0
                else { return nil }
                return String(decoding: outcome.stdout, as: UTF8.self)
            },
            connectorRuns: {
                guard let helper else { return false }
                // The smallest agent-shaped cage: a port, so a connector,
                // and /bin/true. The helper refuses (125) where the
                // connector cannot read the cage's sockets.
                var arguments = ["--confine", String(LinuxWallChoice.cageFloorABI)]
                for root in ["/usr", "/bin", "/lib", "/lib64"] { arguments += ["--read", root] }
                arguments += ["--tcp", "9", "--", "/bin/true", "true"]
                let outcome = BoundedProcess.run(
                    helper, arguments, environment: [:], timeout: 10, workingDirectory: "/")
                return outcome?.status == 0
            },
            path: environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        )
    }
}
#endif
