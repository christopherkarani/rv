/// Which wall a Linux machine gets for a box (plan pieces 8.0 and 8.11).
/// Pure: `LinuxHostProbe` reads the machine into `LinuxHostFacts`;
/// `LinuxWallChoice.choose` turns the facts into the wall, in this order:
///
/// Both walls need Landlock ABI 4 or later (Linux 6.7), seccomp filters and
/// `rv-isolation-exec`: the cage is made of them, and rv confines
/// Firecracker with them (`FirecrackerLimits`).
///
/// 1. with a usable `/dev/kvm`, `rv-microvm` installed and an architecture
///    the box is proved on: the Firecracker micro-VM (the same agent image
///    and relays as the Mac micro-VM, no network card);
/// 2. otherwise the agent cage (`LinuxAgentCage`), but not for root: its
///    files in `/etc` would be the agent's to read;
/// 3. user namespaces, when this rv has a namespace wall (piece 8.9; no
///    build has one yet, so this step never picks today);
/// 4. otherwise no box: one line says why, and agents run on the lean
///    defaults. rv never runs a weaker wall silently.
///
/// Why the micro-VM was passed over where `/dev/kvm` exists is kept, so
/// `rv doctor` can say what would get it.

/// What `LinuxHostProbe` read from this machine.
public struct LinuxHostFacts: Equatable, Sendable {
    public enum KVM: Equatable, Sendable {
        /// `/dev/kvm` opened read-write.
        case usable
        /// `/dev/kvm` exists but this user may not open it.
        case notPermitted
        /// No `/dev/kvm`: no virtualization here (most containers, many
        /// cloud VMs without nested virtualization).
        case absent
    }

    public enum UserNamespaces: Equatable, Sendable {
        case available
        /// Unprivileged user namespaces are limited by AppArmor
        /// (`kernel.apparmor_restrict_unprivileged_userns`, Ubuntu 24.04).
        case restrictedByAppArmor
        /// Turned off (`user.max_user_namespaces` 0, or Debian's
        /// `kernel.unprivileged_userns_clone` 0).
        case disabled
    }

    public var kvm: KVM
    /// The `rv-microvm` beside rv, which gets its own pinned Firecracker.
    public var microVMHelper: String?
    /// What `uname -m` says of this rv's build: `x86_64` or `aarch64`.
    public var architecture: String
    /// The Landlock ABI the kernel reports (0 when it has none), as
    /// `rv-isolation-exec --landlock-abi` prints it. Nil when the helper
    /// is missing or its probe failed.
    public var landlockABI: Int?
    /// Whether the kernel can install the cage's socket filter.
    public var socketFilter: Bool
    /// Whether the cage's connector can copy a caged process's sockets
    /// (`pidfd_getfd`): not in a container without CAP_SYS_PTRACE, nor
    /// under `kernel.yama.ptrace_scope` 2 or 3.
    public var connector: Bool
    /// `uname -r`, for the doctor line only: never used to infer an ABI.
    public var kernelRelease: String?
    public var userNamespaces: UserNamespaces
    /// rv runs as root, and so would an agent in the cage.
    public var root: Bool

    public init(
        kvm: KVM,
        microVMHelper: String?,
        architecture: String = "x86_64",
        landlockABI: Int?,
        socketFilter: Bool,
        connector: Bool = true,
        kernelRelease: String?,
        userNamespaces: UserNamespaces,
        root: Bool = false
    ) {
        self.kvm = kvm
        self.microVMHelper = microVMHelper
        self.architecture = architecture
        self.landlockABI = landlockABI
        self.socketFilter = socketFilter
        self.connector = connector
        self.kernelRelease = kernelRelease
        self.userNamespaces = userNamespaces
        self.root = root
    }
}

/// The walls a Linux box can have, strongest first.
public enum LinuxWall: Equatable, Sendable {
    /// Started through this `rv-microvm`.
    case firecracker(helper: String)
    case agentCage(landlockABI: Int)
    case namespaceWall
}

/// What the agent cage does not keep an agent from on an older kernel.
/// The network, Unix sockets and signals are not among them: the socket
/// filter and the connector close those on every kernel the cage runs on
/// (signals below ABI 6 and Unix sockets below ABI 9 through the
/// connector).
public enum LinuxAgentCageGap: String, CaseIterable, Equatable, Sendable {
    /// `ioctl` on any device it opens (Landlock ABI 5, Linux 6.10).
    case deviceIoctl

    public var closedAt: Int {
        switch self {
        case .deviceIoctl: 5
        }
    }

    public var summary: String {
        switch self {
        case .deviceIoctl: "ioctl on devices is not blocked"
        }
    }

    public static func open(atABI abi: Int) -> [LinuxAgentCageGap] {
        allCases.filter { abi < $0.closedAt }
    }
}

public struct LinuxWallChoice: Equatable, Sendable {
    /// Why a stronger wall was not picked, when that can be fixed.
    public enum PassedOver: Equatable, Sendable {
        /// `/dev/kvm` exists but this user cannot open it.
        case kvmNotPermitted
        /// KVM works but `rv-microvm` is not installed beside rv.
        case microVMHelperMissing
        /// KVM works, but no box was ever proved on this architecture.
        case architectureNotProved(String)
    }

    /// Why this machine gets no box.
    public enum NoWall: Error, Equatable, Sendable, CustomStringConvertible {
        /// `"\(error)"` prints `summary`, never the case name.
        public var description: String { summary }

        /// `rv-isolation-exec` is missing or did not answer.
        case cageHelperUnavailable
        /// No Landlock, or it is disabled.
        case noLandlock
        /// Landlock without network rules (before Linux 6.7).
        case landlockTooOld(abi: Int)
        /// No seccomp filters (CONFIG_SECCOMP_FILTER).
        case noSocketFilter
        /// The connector cannot copy a caged process's sockets.
        case connectorBlocked
        /// The VM is all root gets.
        case cageAsRoot
    }

    public enum Outcome: Equatable, Sendable {
        case wall(LinuxWall)
        case none(NoWall)
    }

    /// The lowest Landlock ABI either wall runs under: TCP rules.
    public static let cageFloorABI = 4
    /// Where the box was booted under real Firecracker (`rv-microvm` holds
    /// the same list, `FirecrackerPins.provedArchitectures`).
    static let microVMArchitectures: Set<String> = ["x86_64"]

    public var outcome: Outcome
    public var passedOver: [PassedOver]
    /// What the agent cage leaves open on this kernel; empty for any
    /// other outcome.
    public var gaps: [LinuxAgentCageGap]
    /// Whether a namespace wall would have the kernel support it needs,
    /// for the "can't box here" line. rv has no namespace wall yet.
    public var namespacesAvailable: Bool

    public init(
        outcome: Outcome, passedOver: [PassedOver] = [], gaps: [LinuxAgentCageGap] = [],
        namespacesAvailable: Bool = false
    ) {
        self.outcome = outcome
        self.passedOver = passedOver
        self.gaps = gaps
        self.namespacesAvailable = namespacesAvailable
    }

    /// `namespaceWallBuilt`: whether this rv has a namespace wall
    /// (piece 8.9). False in every build so far.
    public static func choose(_ facts: LinuxHostFacts, namespaceWallBuilt: Bool = false) -> LinuxWallChoice {
        var passedOver: [PassedOver] = []
        var microVM: String?
        switch facts.kvm {
        case .usable where microVMArchitectures.contains(facts.architecture) == false:
            passedOver.append(.architectureNotProved(facts.architecture))
        case .usable:
            microVM = facts.microVMHelper
            if microVM == nil { passedOver.append(.microVMHelperMissing) }
        case .notPermitted:
            passedOver.append(.kvmNotPermitted)
        case .absent:
            break
        }
        let namespaces = facts.userNamespaces == .available
        if let microVM, case .success = kernelFloor(facts) {
            return LinuxWallChoice(outcome: .wall(.firecracker(helper: microVM)))
        }
        switch cage(facts) {
        case .success(let abi):
            return LinuxWallChoice(
                outcome: .wall(.agentCage(landlockABI: abi)), passedOver: passedOver,
                gaps: LinuxAgentCageGap.open(atABI: abi), namespacesAvailable: namespaces)
        case .failure where namespaceWallBuilt && namespaces:
            return LinuxWallChoice(outcome: .wall(.namespaceWall), passedOver: passedOver, namespacesAvailable: true)
        case .failure(let reason):
            return LinuxWallChoice(outcome: .none(reason), passedOver: passedOver, namespacesAvailable: namespaces)
        }
    }

    /// The Landlock ABI the agent cage would run under here, whether or not
    /// the VM could, or why it can't.
    public static func cage(_ facts: LinuxHostFacts) -> Result<Int, NoWall> {
        kernelFloor(facts).flatMap { facts.root ? .failure(.cageAsRoot) : .success($0) }
    }

    /// What both walls need of the kernel.
    private static func kernelFloor(_ facts: LinuxHostFacts) -> Result<Int, NoWall> {
        guard let abi = facts.landlockABI else { return .failure(.cageHelperUnavailable) }
        guard abi > 0 else { return .failure(.noLandlock) }
        guard abi >= cageFloorABI else { return .failure(.landlockTooOld(abi: abi)) }
        guard facts.socketFilter else { return .failure(.noSocketFilter) }
        return facts.connector ? .success(abi) : .failure(.connectorBlocked)
    }

    /// Short machine name of the outcome, for `--json`.
    public var wallName: String {
        switch outcome {
        case .wall(.firecracker): "firecracker"
        case .wall(.agentCage): "agent-cage"
        case .wall(.namespaceWall): "namespace-wall"
        case .none: "none"
        }
    }

    /// The `rv doctor` line: the wall this machine gets, then what it
    /// leaves open or what would get a stronger one.
    public var doctorLine: String {
        var parts: [String]
        switch outcome {
        case .wall(.firecracker):
            parts = ["Firecracker micro-VM (KVM)"]
        case .wall(.agentCage(let abi)):
            parts = ["agent cage (Landlock ABI \(abi), seccomp)"]
            parts += gaps.map(\.summary)
        case .wall(.namespaceWall):
            parts = ["namespace wall"]
        case .none(let reason):
            parts = ["can't box here: \(reason.summary); agents run on the lean defaults"]
            if namespacesAvailable {
                parts.append("a namespace wall could work on this kernel, but rv does not have one yet")
            }
        }
        parts += passedOver.map(\.hint)
        return parts.joined(separator: "; ")
    }
}

extension LinuxWallChoice.PassedOver {
    public var hint: String {
        switch self {
        case .kvmNotPermitted:
            "/dev/kvm is here but you can't open it; add yourself to the kvm group for the micro-VM"
        case .microVMHelperMissing:
            "KVM works, but rv-microvm is not installed beside rv (reinstall rv for the micro-VM)"
        case .architectureNotProved(let architecture):
            "KVM works, but rv has not proved the micro-VM on \(architecture) yet"
        }
    }
}

extension LinuxWallChoice.NoWall {
    public var summary: String {
        switch self {
        case .cageHelperUnavailable:
            "rv-isolation-exec is missing or did not answer (reinstall rv)"
        case .noLandlock:
            "no Landlock (it needs Linux 6.7 or later with lsm=landlock)"
        case .landlockTooOld(let abi):
            "Landlock ABI \(abi) has no network rules (it needs Linux 6.7, ABI 4)"
        case .noSocketFilter:
            "this kernel has no seccomp filters"
        case .connectorBlocked:
            "this host does not let rv read a caged process's sockets (a container without "
                + "CAP_SYS_PTRACE, or kernel.yama.ptrace_scope 2 or 3)"
        case .cageAsRoot:
            "an agent that runs as root could read root's own files, such as the keys in /etc"
        }
    }
}
