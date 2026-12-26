#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore
import RVDomain
import RVPolicy
import RVSecrets

/// The keys one launch gets beside its profile's own, and for an agent in a
/// box its way to ask for more.
struct BoxLaunchKeys: Sendable {
    var lease: SecretLease
    /// rv's gateway, for a box agent: relayed from the start, so a key that
    /// arrives later works.
    var port: Int?
    var desk: BoxKeyDesk?
}

extension SecretLaunchBroker {
    /// `held` and `set`: what the launch has already.
    ///
    /// An agent in a box starts with its user's keys (``BoxProjectKeys``),
    /// in the VM and in the Mac cage alike; a key the project keeps in its
    /// own files stays the project's.
    ///
    /// Plan 5.3: the cage and the box VM run on the `masked` box copy, so
    /// its masked keys are swapped back at the gateway (never over a
    /// variable already set). The VM's own copy keeps the placeholders of an
    /// earlier session; they are stable per project, so they match.
    func boxKeys(
        _ request: IsolatedLaunchRequest, project: String, held: SecretLease, set: [(name: String, value: String)],
        masked: BoxCopySecretMask.Manifest, port preferred: Int?
    ) -> BoxLaunchKeys {
        var keys = BoxLaunchKeys(lease: .empty)
        if let agent = boxSeatAgent(profile: request.microVMProfile, command: request.command) ?? cagedAgent(request),
            let home = HomeDirectory.processValidatedHome(), let port = startedGatewayPort(preferring: preferred)
        {
            let (lease, choice) = leaseProjectKeys(
                project: project, home: home, agent: agent, taken: Set(set.map(\.name)).union(masked.variables), gatewayPort: preferred)
            keys.lease = lease
            keys.port = port
            // The cage's desk needs the private home a profile brings.
            if request.microVMProfile != nil || request.resources != nil {
                keys.desk = BoxKeyDesk(BoxKeyDesk.Setup(
                    project: project, agent: agent, configDirectory: keyDirectory, choice: choice, port: port,
                    lease: held.merging(lease), masked: masked))
            }
        }
        keys.lease = keys.lease.merging(
            leaseMasked(masked, taken: Set(set.map(\.name)).union(keys.lease.environment.map(\.name))))
        return keys
    }

    /// The runtime exists and has not started. From here on only it (or the
    /// box holder it joins) spends `lease`, and any key `desk` gives it
    /// later; requests an `approve` rule matches go to `approver`, and the
    /// box edge rules (GitHub, publish, AWS) read what leaves on rv's keys.
    func start(
        _ lease: SecretLease, desk keys: BoxLaunchKeys?, project: String, runtime: String, processGroup: ProcessGroupFact,
        joining request: IsolatedLaunchRequest, approver: SecretRequestApprover?
    ) {
        let own: @Sendable (SecretLease) -> Void = { [self] lease in
            bind(lease, processGroup: processGroup, joining: request)
            if let approver { bind(lease, approver: approver) }
            guardEdge(lease, projectRoot: project)
        }
        own(lease)
        guard let desk = keys?.desk else { return }
        let group = processGroup.pgid.rawValue
        desk.open(ended: { kill(-group, 0) != 0 && errno == ESRCH }) { [self] name in
            guard case .success(let one) = self.lease(names: [name], agent: desk.agent, runtime: runtime, project: project),
                one.placeholders.isEmpty == false
            else { return nil }
            bind(one, runtime: runtime)
            own(one)
            return one
        }
    }
}
