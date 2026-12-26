import Foundation

/// One IPC frame plus whether this connection's handshake is now accepted.
public struct IncomingReply: Sendable, Equatable {
    public var frame: Data
    public var handshakeAccepted: Bool

    public init(frame: Data, handshakeAccepted: Bool) {
        self.frame = frame
        self.handshakeAccepted = handshakeAccepted
    }
}
