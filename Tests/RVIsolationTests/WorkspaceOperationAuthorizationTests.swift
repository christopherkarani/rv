import Foundation
import Testing
@testable import RVIsolation

/// The permit table in `docs/security/box-permits.md`, cell by cell. A new
/// control op or component role fails here until someone decides its row.
struct WorkspaceOperationAuthorizationTests {
    private static let roles: [TrustedRVComponentRole?] =
        [nil] + TrustedRVComponentRole.allCases.map { $0 as TrustedRVComponentRole? }

    private static let handshake: [WorkspaceControlOp] = [.hello, .capabilities, .ping]
    private static let inspect: [WorkspaceControlOp] = [.describeWorkspace, .listRuntimes]
    private static let boxSession: [WorkspaceControlOp] = [
        .launchRuntime, .ensureTerminalRuntime, .cancelRuntime, .detach,
        .subscribeTerminal, .unsubscribeTerminal, .terminalInput,
        .acquireTerminalInput, .releaseTerminalInput, .resizeTerminal,
    ]
    private static let comeHome: [WorkspaceControlOp] = [.closeWorkspace]
    private static let identityLaunch: [WorkspaceControlOp] = [.launchAgentRuntime, .launchCustomRuntime]
    private static let hostEvent: [WorkspaceControlOp] = [
        .workspaceClosed, .terminalReplayBegin, .terminalReplay, .terminalReplayEnd,
        .terminalOutput, .terminalInputOwner, .terminalWindow, .runtimeExited, .terminalOverflow,
    ]
    /// Ops that name one runtime (`WorkspaceControlRequestPayload.targetRuntime`).
    private static let namesRuntime: [WorkspaceControlOp] = [
        .cancelRuntime, .subscribeTerminal, .unsubscribeTerminal, .terminalInput,
        .acquireTerminalInput, .releaseTerminalInput, .resizeTerminal,
    ]

    private static func peer(_ role: TrustedRVComponentRole?) -> PlatformPeerEvidence {
        PlatformPeerEvidence(
            processID: 4242, effectiveUserID: 501, auditToken: nil,
            codeIdentity: PeerCodeIdentity(
                identifier: "permit-table", teamIdentifier: nil, cdHash: Data([7]),
                executablePath: "/permit-table", isAdHoc: true, hardenedRuntime: true,
                injectionExceptions: []),
            componentRole: role)
    }

    @Test func everyOpHasOneClass() {
        let table: [(WorkspaceOperationAuthorization.OperationClass, [WorkspaceControlOp])] = [
            (.handshake, Self.handshake), (.inspect, Self.inspect), (.boxSession, Self.boxSession),
            (.comeHome, Self.comeHome), (.identityLaunch, Self.identityLaunch), (.hostEvent, Self.hostEvent),
        ]
        var seen: Set<String> = []
        for (expected, operations) in table {
            for operation in operations {
                #expect(WorkspaceOperationAuthorization.operationClass(operation) == expected, "\(operation)")
                #expect(seen.insert(operation.rawValue).inserted, "\(operation) listed twice")
            }
        }
        // 27 ops on the wire today. A new op must be added to one list above.
        #expect(seen.count == 27)
    }

    @Test func handshakeNeedsAnyComponentRole() {
        for role in Self.roles {
            for operation in Self.handshake {
                #expect(
                    WorkspaceOperationAuthorization.permits(operation, peer: Self.peer(role)) == (role != nil),
                    "\(operation) for \(String(describing: role))")
            }
        }
    }

    @Test func inspectIsForTheCLITheServiceAndAHost() {
        let allowed: Set<TrustedRVComponentRole> = [.cli, .service, .workspaceHost]
        for role in Self.roles {
            for operation in Self.inspect {
                #expect(
                    WorkspaceOperationAuthorization.permits(operation, peer: Self.peer(role))
                        == (role.map(allowed.contains) ?? false),
                    "\(operation) for \(String(describing: role))")
            }
        }
    }

    @Test func boxSessionAndComingHomeAreForThePinnedCLIOnly() {
        for role in Self.roles {
            for operation in Self.boxSession + Self.comeHome {
                #expect(
                    WorkspaceOperationAuthorization.permits(operation, peer: Self.peer(role)) == (role == .cli),
                    "\(operation) for \(String(describing: role))")
            }
        }
    }

    @Test func identityLaunchAndHostEventsAreForNobody() {
        for role in Self.roles {
            for operation in Self.identityLaunch + Self.hostEvent {
                #expect(
                    WorkspaceOperationAuthorization.permits(operation, peer: Self.peer(role)) == false,
                    "\(operation) for \(String(describing: role))")
            }
        }
    }

    @Test func aPermitLaunchedRuntimeStaysClosedEvenToTheCLI() {
        for role in Self.roles {
            for operation in Self.namesRuntime {
                #expect(
                    WorkspaceOperationAuthorization.permits(
                        operation, peer: Self.peer(role), runtimeHasAgentInstance: true) == false,
                    "\(operation) for \(String(describing: role))")
                #expect(
                    WorkspaceOperationAuthorization.permits(
                        operation, peer: Self.peer(role), runtimeHasAgentInstance: false) == (role == .cli),
                    "\(operation) for \(String(describing: role))")
            }
        }
    }

    @Test func comingHomeWaitsForAPermitLaunchedRuntime() {
        for role in Self.roles {
            #expect(
                WorkspaceOperationAuthorization.permits(
                    .closeWorkspace, peer: Self.peer(role), runtimeHasAgentInstance: true) == false,
                "close for \(String(describing: role))")
            #expect(
                WorkspaceOperationAuthorization.permits(
                    .closeWorkspace, peer: Self.peer(role), runtimeHasAgentInstance: false) == (role == .cli),
                "close for \(String(describing: role))")
        }
    }

    @Test func onlyRuntimeOpsNameARuntime() {
        let runtime = UUID()
        let naming: [WorkspaceControlRequestPayload] = [
            .cancelRuntime(.init(runtime: runtime)),
            .subscribeTerminal(.init(runtime: runtime)),
            .unsubscribeTerminal(.init(runtime: runtime)),
            .terminalInput(.init(runtime: runtime, bytes: "")),
            .acquireTerminalInput(.init(runtime: runtime)),
            .releaseTerminalInput(.init(runtime: runtime)),
            .resizeTerminal(.init(runtime: runtime, rows: 24, columns: 80)),
        ]
        #expect(naming.compactMap(\.operation) == Self.namesRuntime)
        for payload in naming {
            #expect(payload.targetRuntime == runtime, "\(String(describing: payload.operation))")
        }
        let others: [WorkspaceControlRequestPayload] = [
            .hello(.init()), .capabilities, .ping, .describeWorkspace, .listRuntimes,
            .launchRuntime(.init()), .ensureTerminalRuntime(.init()), .closeWorkspace, .detach,
            .unsupported(.terminalOutput), .unknown(rawOperation: "x"),
        ]
        for payload in others {
            #expect(payload.targetRuntime == nil, "\(payload.rawOperation)")
        }
    }
}
