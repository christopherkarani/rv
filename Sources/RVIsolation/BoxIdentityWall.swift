import Foundation
import RVDomain

/// Why an approved agent launch cannot go into the micro-VM. Each case is a
/// refusal at preparation: nothing is retained, nothing is reviewable.
enum BoxIdentityWallRefusal: Error, Sendable, Equatable {
    /// A custom executable is measured on the host by content digest; the
    /// host cannot measure a binary inside the guest image, so the permit
    /// would authorize bytes nobody checked.
    case customExecutableInVM
    /// rv's agent image has no agent with this program name.
    case agentNotInImage(String)
    /// The definition's profile grants host paths (links other than the
    /// agent's own, read/write trees, files, credential copies). A guest
    /// sees only the project, so these grants cannot be honoured.
    case hostPathGrants(profile: String)
    /// The image reference or guest path does not form a valid VM wall.
    case invalidImage
    /// The executable or argv failed `IsolatedCommand` validation.
    case invalidCommand
}

/// Default size of a project's VM (plan piece 1.6): 2 CPUs and 2 GB.
struct BoxVMSize: Sendable, Equatable {
    var cpus: Int
    var memoryMiB: Int

    static let standard = BoxVMSize(cpus: 2, memoryMiB: 2048)
}

/// What one approved launch runs as, after the wall is chosen. Pure: the
/// supervisor feeds it into `WorkspaceLaunchIntent` (what the owner
/// reviews) and into `prepareSeatbelt` / `prepareMicroVM` (what spawns).
struct BoxIdentityWallLaunch: Sendable, Equatable {
    /// The wall the intent binds.
    let wall: WorkspaceLaunchWall
    /// The command that runs behind the wall. In the cage this is the host
    /// executable; in a VM it is the image's own copy of the agent.
    let command: IsolatedCommand
    /// The VM to boot, nil for the cage.
    let microVM: MicroVMLaunchOptions?
    /// The profile the spawn applies. A VM launch drops the agent's own
    /// executable link: the guest runs the image's binary, not the host's.
    let profile: RuntimeResourceProfile?
}

/// The functional core of plan piece 1.2: an approved (permit-launched)
/// agent goes through the same prepare, review, permit, redeem door as
/// before, and the wall it asked for becomes part of what is reviewed.
///
/// Before this, identity launches were cage-only and the supervisor refused
/// a VM for any launch that carried an agent definition.
enum BoxIdentityWall {
    /// Resolves the wall for one identity launch.
    ///
    /// - `named`: true for a trusted definition, false for a custom
    ///   executable (digest-pinned, host-measured: cage only).
    /// - `definitionID`: the definition's id; its own executable link is the
    ///   one a VM launch replaces with the guest binary.
    /// - `hostExecutable`: the executable the definition resolved on the
    ///   host. Its last path component picks the agent in the image.
    static func resolve(
        kind: WorkspaceLaunchWallKind,
        named: Bool,
        definitionID: String,
        hostExecutable: String,
        arguments: [String],
        profile: RuntimeResourceProfile?,
        image: BoxAgentImage = .current,
        size: BoxVMSize = .standard
    ) -> Result<BoxIdentityWallLaunch, BoxIdentityWallRefusal> {
        switch kind {
        case .cage:
            guard let command = IsolatedCommand(executable: hostExecutable, arguments: arguments) else {
                return .failure(.invalidCommand)
            }
            return .success(BoxIdentityWallLaunch(wall: .cage, command: command, microVM: nil, profile: profile))
        case .linuxVM:
            guard named else { return .failure(.customExecutableInVM) }
            guard let agent = image.agent(forHostExecutable: hostExecutable) else {
                let name = hostExecutable.split(separator: "/").last.map(String.init) ?? hostExecutable
                return .failure(.agentNotInImage(name))
            }
            let guestProfile = profile.map { vmProfile($0, definitionID: definitionID) }
            if let guestProfile, guestProfile.grantsHostPaths {
                return .failure(.hostPathGrants(profile: guestProfile.id))
            }
            guard let vm = WorkspaceLaunchVM(image: image.reference, guestExecutable: agent.guestPath),
                let options = MicroVMLaunchOptions(image: vm.image, cpus: size.cpus, memoryMiB: size.memoryMiB)
            else {
                return .failure(.invalidImage)
            }
            guard let command = IsolatedCommand(executable: agent.guestPath, arguments: arguments) else {
                return .failure(.invalidCommand)
            }
            return .success(BoxIdentityWallLaunch(
                wall: .linuxVM(vm), command: command, microVM: options, profile: guestProfile))
        }
    }

    /// The profile a guest launch applies: the definition's profile without
    /// the agent's own executable link (the guest has its own binary). Every
    /// other grant stays, so `grantsHostPaths` still refuses real host paths.
    static func vmProfile(_ profile: RuntimeResourceProfile, definitionID: String) -> RuntimeResourceProfile {
        var stripped = profile
        stripped.executableLinks.removeAll { $0.name == definitionID }
        return stripped
    }
}

extension PreparedSelectionKind {
    var isNamed: Bool {
        if case .named = self { return true }
        return false
    }
}
