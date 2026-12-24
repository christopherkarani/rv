import RVDomain
import RVIPC
import RVPresentation
import Testing
@testable import RVCLI

struct ServiceDiagnosticRoutingTests {
    @Test func unavailableServiceReturnsLocalReadinessWithoutSending() async throws {
        let transport = ScriptedTransport(
            ack: validAck,
            helloError: .connectFailed
        )

        let result = try await isolatedClient(transport: transport).diagnostics()

        #expect(result == .local(.init(cause: .down, corePacksReady: true)))
        #expect(
            ServiceHealth.inspect(result)
                == .down(.local(.init(corePacksReady: true, serviceSemver: nil, launchAgent: .missing)))
        )
        #expect(transport.sendCount == 0)
    }

    @Test func malformedHelloIsTypedFailureNotMissingService() async throws {
        let transport = ScriptedTransport(
            ack: validAck,
            helloError: .decodeFailed
        )

        let result = try await isolatedClient(transport: transport).diagnostics()

        #expect(
            result == .local(
                .init(
                    cause: .requestFailed(.transport(.decodeFailed)),
                    corePacksReady: true
                )
            )
        )
        #expect(transport.sendCount == 0)
    }

    @Test func protocolSkewReturnsLocalReadinessWithoutSending() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(
                protocolName: "rv.ipc.v0",
                serviceSemver: "1.0.0",
                status: .ok
            )
        )

        let result = try await isolatedClient(transport: transport).diagnostics()

        #expect(
            result == .local(
                .init(
                    cause: .skew(.protocolMismatch),
                    corePacksReady: true,
                    serviceSemver: "1.0.0"
                )
            )
        )
        #expect(transport.sendCount == 0)
        #expect(transport.invalidationCount == 1)
        #expect(
            ServiceHealth.inspect(result)
                == .skew(
                    reason: .protocolMismatch,
                    source: .local(
                        .init(
                            corePacksReady: true,
                            serviceSemver: "1.0.0",
                            launchAgent: .missing
                        )
                    )
                )
        )
    }

    @Test func majorVersionSkewReturnsLocalReadinessWithoutSending() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(
                protocolName: "rv.ipc.v1",
                serviceSemver: "2.0.0",
                status: .ok
            )
        )

        let result = try await isolatedClient(transport: transport).diagnostics()

        #expect(
            result == .local(
                .init(
                    cause: .skew(.majorVersionMismatch),
                    corePacksReady: true,
                    serviceSemver: "2.0.0"
                )
            )
        )
        #expect(transport.sendCount == 0)
        #expect(transport.invalidationCount == 1)
    }

    @Test func rejectedCoreHandshakeReportsUnavailableLocalCoreWithoutSending() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(
                protocolName: "rv.ipc.v1",
                serviceSemver: "1.0.0",
                status: .skew(.corePacksUnavailable)
            )
        )

        let result = await ServiceClient.missingCore(transport: transport).diagnostics()

        #expect(
            result == .local(
                .init(
                    cause: .skew(.corePacksUnavailable),
                    corePacksReady: false,
                    serviceSemver: "1.0.0"
                )
            )
        )
        #expect(transport.sendCount == 0)
        #expect(transport.invalidationCount == 1)
    }

    @Test func unmappedDaemonRefusalSurfacesAsRejectedWithoutWireDetail() async throws {
        let transport = ScriptedTransport(
            ack: HelloAckView(
                protocolName: "rv.ipc.v1",
                serviceSemver: "1.0.0",
                status: .skew(.protocolSkew)
            )
        )
        let client = try isolatedClient(transport: transport)

        let result = await client.diagnostics()
        let status = await client.status()

        #expect(
            result == .local(
                .init(
                    cause: .skew(.rejected),
                    corePacksReady: true,
                    serviceSemver: "1.0.0"
                )
            )
        )
        #expect(status.lastError == "handshake rejected")
        #expect(status.lastError?.contains("protocol") == false)
        #expect(transport.sendCount == 0)
    }

    @Test func wrongResponseReturnsTypedLocalFallback() async throws {
        let transport = ScriptedTransport(
            ack: validAck,
            responseResult: .listPacks(.init(packs: [], enabledCount: 0, totalCount: 0))
        )

        let result = try await isolatedClient(transport: transport).diagnostics()

        #expect(
            result == .local(
                .init(
                    cause: .requestFailed(.unexpectedResponse),
                    corePacksReady: true,
                    serviceSemver: "1.0.0"
                )
            )
        )
    }
}

private let validAck = HelloAckView(
    protocolName: "rv.ipc.v1",
    serviceSemver: "1.0.0",
    status: .ok
)
