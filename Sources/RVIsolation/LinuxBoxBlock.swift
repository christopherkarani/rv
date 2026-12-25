import RVDomain

/// Why a Linux machine can't run a box's VM. The first thing to put right
/// comes first. `LinuxWallChoice` decides; this only reads what it chose.
package enum LinuxBoxBlock: Equatable, Sendable {
    case noKVM
    case kvmNotPermitted
    case helperMissing
    case architecture(String)
    /// Firecracker runs inside rv's own limits, and the kernel lacks one.
    case limits(LinuxWallChoice.NoWall)

    /// Nil when a box gets the VM.
    package init?(_ facts: LinuxHostFacts) {
        let choice = LinuxWallChoice.choose(facts)
        if case .wall(.firecracker) = choice.outcome { return nil }
        switch choice.passedOver.first {
        case .kvmNotPermitted: self = .kvmNotPermitted
        case .microVMHelperMissing: self = .helperMissing
        case .architectureNotProved(let architecture): self = .architecture(architecture)
        case nil:
            guard facts.kvm != .absent, case .none(let reason) = choice.outcome else {
                self = .noKVM
                return
            }
            self = .limits(reason)
        }
    }

    /// Follows "No box can start here: ".
    package var reason: String {
        switch self {
        case .noKVM: "it runs in a virtual machine of its own, and this machine has no KVM"
        case .kvmNotPermitted: "it runs in a virtual machine of its own, and you may not open /dev/kvm"
        case .helperMissing: "rv-microvm is not installed next to rv"
        case .architecture(let name): "rv's boxes are not proved on \(name) yet"
        case .limits(let reason): reason.summary
        }
    }

    /// The step that would change it; nil when nothing here does.
    package var fix: String? {
        switch self {
        case .noKVM:
            "turn on virtualization in the BIOS, or on a cloud server choose one with nested virtualization"
        case .kvmNotPermitted: "sudo usermod -aG kvm $USER, then log out and in again"
        case .helperMissing: "reinstall rv: curl -fsSL https://rykanv.com/install | sh"
        case .architecture, .limits: nil
        }
    }
}
