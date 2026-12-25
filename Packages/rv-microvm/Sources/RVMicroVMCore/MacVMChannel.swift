import Darwin
import Foundation
import Synchronization

/// Frames over one connected stream socket. Sends are serialized, so the
/// output pump and the exit report never interleave bytes. Receiving is for
/// one reader thread.
public final class MacVMChannel: Sendable {
    public let descriptor: Int32
    private let writeLock = Mutex(())
    private let decoder = Mutex(MacVMFrameDecoder())

    public init(descriptor: Int32) {
        self.descriptor = descriptor
        // A vanished peer must surface as EPIPE from `send`, not SIGPIPE.
        SocketBridge.suppressSigpipe(descriptor)
    }

    /// False once the peer is gone.
    @discardableResult
    public func send(_ frame: MacVMFrame) -> Bool {
        let bytes = frame.encoded()
        return writeLock.withLock { _ in writeAll(descriptor, bytes) }
    }

    /// Next frame; nil at end of stream or on a read error.
    public func receive() throws(MacVMProtocolError) -> MacVMFrame? {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let pending = try decoder.withLock { decoder throws(MacVMProtocolError) in try decoder.next() }
            if let pending { return pending }
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count <= 0 { return nil }
            decoder.withLock { $0.append(Data(buffer[0..<count])) }
        }
    }

    /// Ends both directions; a blocked `receive` on either side returns nil.
    public func shutdown() {
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
    }
}

/// Writes every byte, retrying on EINTR. False on any other failure.
public func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var offset = 0
        while offset < raw.count {
            let written = write(descriptor, base + offset, raw.count - offset)
            if written < 0, errno == EINTR { continue }
            if written <= 0 { return false }
            offset += written
        }
        return true
    }
}
