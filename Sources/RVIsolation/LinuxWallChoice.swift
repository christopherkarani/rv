/// Which wall a Linux machine gets for a box (plan pieces 8.0 and 8.11).
/// Pure: `LinuxHostProbe` reads the machine into `LinuxHostFacts`;
/// `LinuxWallChoice.choose` turns the facts into the wall, in this order:
///
/// 1. a usable `/dev/kvm` and Firecracker installed: the Firecracker
///    micro-VM (the same agent image and relays as the Mac micro-VM, no
///    network card);
/// 2. Landlock ABI 4 or later (Linux 6.7), seccomp filters and
///    `rv-isolation-exec`: the agent cage (`LinuxAgentCage`);
/// 3. user namespaces, when this rv has a namespace wall (piece 8.9; no
///    build has one yet, so this step never picks today);
/// 4. otherwise no box: one line says why, and agents run on the lean
///    defaults. rv never runs a weaker wall silently.
///
/// A wall that was passed over for a fixable reason (KVM there but not
/// usable by this user, Firecracker not installed) is kept, so
/// `rv doctor` can say what would get the stronger one.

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
    /// The `firecracker` binary rv would start, when one is installed.
    public var firecracker: String?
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

    public init(
        kvm: KVM,
        firecracker: String?,
        landlockABI: Int?,
        socketFilter: Bool,
        connector: Bool = true,
        kernelRelease: String?,
        userNamespaces: UserNamespaces
    ) {
        self.kvm = kvm
        self.firecracker = firecracker
        self.landlockABI = landlockABI
        self.socketFilter = socketFilter
        self.connector = connector
        self.kernelRelease = kernelRelease
        self.userNamespaces = userNamespaces
    }
}

/// The walls a Linux box can have, strongest first.
public enum LinuxWall: Equatable, Sendable {
    case firecracker(binary: String)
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
        /// KVM works but Firecracker is not installed.
        case firecrackerMissing
    }

    /// Why this machine gets no box.
    public enum NoWall: Equatable, Sendable {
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
    }

    public enum Outcome: Equatable, Sendable {
        case wall(LinuxWall)
        case none(NoWall)
    }

    /// The lowest Landlock ABI the agent cage runs under: TCP rules.
    public static let cageFloorABI = 4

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
        switch facts.kvm {
        case .usable:
            if let binary = facts.firecracker {
                return LinuxWallChoice(outcome: .wall(.firecracker(binary: binary)))
            }
            passedOver.append(.firecrackerMissing)
        case .notPermitted:
            passedOver.append(.kvmNotPermitted)
        case .absent:
            break
        }
        let namespaces = facts.userNamespaces == .available
        let cage: NoWall?
        switch facts.landlockABI {
        case nil:
            cage = .cageHelperUnavailable
        case let abi? where abi <= 0:
            cage = .noLandlock
        case let abi? where abi < cageFloorABI:
            cage = .landlockTooOld(abi: abi)
        case .some where facts.socketFilter == false:
            cage = .noSocketFilter
        case .some where facts.connector == false:
            cage = .connectorBlocked
        case let abi?:
            return LinuxWallChoice(
                outcome: .wall(.agentCage(landlockABI: abi)), passedOver: passedOver,
                gaps: LinuxAgentCageGap.open(atABI: abi), namespacesAvailable: namespaces)
        }
        if namespaceWallBuilt, namespaces {
            return LinuxWallChoice(outcome: .wall(.namespaceWall), passedOver: passedOver, namespacesAvailable: true)
        }
        // `cage` is set on every path that reaches here.
        return LinuxWallChoice(
            outcome: .none(cage ?? .noLandlock), passedOver: passedOver, namespacesAvailable: namespaces)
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
        case .firecrackerMissing:
            "KVM works; install firecracker for the micro-VM"
        }
    }
}

extension LinuxWallChoice.NoWall {
    public var summary: String {
        switch self {
        case .cageHelperUnavailable:
            "rv-isolation-exec is missing or did not answer (reinstall rv)"
        case .noLandlock:
            "no KVM and no Landlock (it needs Linux 6.7 or later with lsm=landlock)"
        case .landlockTooOld(let abi):
            "no KVM, and Landlock ABI \(abi) has no network rules (it needs Linux 6.7, ABI 4)"
        case .noSocketFilter:
            "no KVM, and this kernel has no seccomp filters"
        case .connectorBlocked:
            "no KVM, and this host does not let rv read a caged process's sockets (a container without "
                + "CAP_SYS_PTRACE, or kernel.yama.ptrace_scope 2 or 3)"
        }
    }
}
