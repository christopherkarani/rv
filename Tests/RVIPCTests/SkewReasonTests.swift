import Foundation
import Testing
import RVDomain
@testable import RVIPC

struct SkewReasonTests {
    @Test func helloSkewReasonsRoundTrip() throws {
        for reason in [
            HelloSkewReason.protocolSkew,
            .majorVersion,
            .corePacksUnavailable,
        ] {
            let ack = HelloAck(status: .skew(reason))
            #expect(try IPCJSON.decode(HelloAck.self, from: IPCJSON.encode(ack)) == ack)
        }
        let healthy = HelloAck(status: .ok)
        #expect(try IPCJSON.decode(HelloAck.self, from: IPCJSON.encode(healthy)) == healthy)
    }

    @Test func handshakeRequiredFailsHelloDecode() {
        let data = Data(
            #"{"ok":false,"protocol":"rv.ipc.v1","serviceSemver":"1.0.0","skewReason":"handshake required"}"#.utf8
        )
        #expect(throws: DecodingError.self) {
            try IPCJSON.decode(HelloAck.self, from: data)
        }
    }

    @Test func unknownReasonStringFailsDecodeInsteadOfYieldingNil() throws {
        let data = Data(
            #"{"ok":false,"protocol":"rv.ipc.v1","serviceSemver":"1.0.0","skewReason":"something_new"}"#.utf8
        )
        #expect(throws: DecodingError.self) {
            try IPCJSON.decode(HelloAck.self, from: data)
        }
    }

    @Test(arguments: [
        #"{"ok":false,"protocol":"rv.ipc.v1","serviceSemver":"1.0.0"}"#,
        #"{"ok":false,"protocol":"rv.ipc.v1","serviceSemver":"1.0.0","skewReason":null}"#,
    ])
    func missingReasonThrows(json: String) {
        #expect(throws: DecodingError.self) {
            try IPCJSON.decode(HelloAck.self, from: Data(json.utf8))
        }
    }

    @Test(arguments: [
        #"{"ok":true,"protocol":"rv.ipc.v1","serviceSemver":"1.0.0","skewReason":"protocol"}"#,
        #"{"ok":true,"protocol":"rv.ipc.v1","serviceSemver":"1.0.0","skewReason":null}"#,
    ])
    func okTrueWithSkewReasonThrows(json: String) {
        #expect(throws: DecodingError.self) {
            try IPCJSON.decode(HelloAck.self, from: Data(json.utf8))
        }
    }
}
