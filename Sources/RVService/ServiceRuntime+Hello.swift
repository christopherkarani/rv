import Foundation
import RVIPC

extension ServiceRuntime {
    /// The reply to a Hello frame (the hook's liveness ping), answered off
    /// the actor and outside `HookAdmission`: transports call it on their
    /// own connection thread before handing any other frame to the
    /// runtime, so a Hello never waits behind queued evaluations. nil:
    /// `body` is not a Hello with a client version, so the runtime handles
    /// it (`handleIncoming`).
    public nonisolated func helloReply(_ body: Data) -> IncomingReply? {
        guard let hello = try? IPCJSON.decode(Hello.self, from: body), hello.clientSemver.isEmpty == false else {
            return nil
        }
        let ack = Self.helloAck(hello, corePacksReady: corePacksReady)
        let data = (try? IPCJSON.encode(ack)) ?? Data()
        switch ack.status {
        case .ok:
            return IncomingReply(frame: data, handshakeAccepted: true)
        case .skew:
            return IncomingReply(frame: data, handshakeAccepted: false)
        }
    }

    /// The handshake verdict: protocol, major version, then core packs.
    static func helloAck(_ hello: Hello, corePacksReady: Bool) -> HelloAck {
        if hello.protocolName != ProtocolVersion.name {
            return HelloAck(status: .skew(HelloSkewReason.protocolSkew))
        }
        if ProtocolVersion.isMajorSkew(clientSemver: hello.clientSemver, serviceSemver: ProtocolVersion.serviceSemver) {
            return HelloAck(status: .skew(HelloSkewReason.majorVersion))
        }
        if !corePacksReady {
            return HelloAck(status: .skew(HelloSkewReason.corePacksUnavailable))
        }
        return HelloAck(status: .ok)
    }
}
