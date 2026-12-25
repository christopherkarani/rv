/// How bytes travel between a box and its host on a relayed vsock
/// connection (`rv_guest_relay.c`): a 4-byte big-endian length, then that
/// many bytes. Length 0 says that this side sends nothing more, which vsock
/// through Firecracker cannot say itself.
enum RelayFrames {
    static let headerBytes = 4
    /// The most bytes one frame carries.
    static let maximum = 32_768
    static let end: [UInt8] = [0, 0, 0, 0]

    /// `bytes`, at most ``maximum`` of them, as one frame.
    static func frame(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        let count = UInt32(bytes.count)
        return [UInt8(count >> 24), UInt8(count >> 16 & 0xff), UInt8(count >> 8 & 0xff), UInt8(count & 0xff)] + bytes
    }

    enum Invalid: Error, Equatable, Sendable { case tooLong(Int) }

    /// Reads frames from a stream that arrives in pieces of any size.
    struct Reader: Sendable {
        private var header: [UInt8] = []
        /// Bytes of the current frame still to come.
        private var left = 0
        /// The other side said its end.
        private(set) var isOver = false

        init() {}

        /// The next carried bytes at the front of `bytes`, taken from it;
        /// nil when more must arrive first, or at the end.
        mutating func next(_ bytes: inout ArraySlice<UInt8>) throws(Invalid) -> ArraySlice<UInt8>? {
            while left == 0 {
                guard isOver == false else { return nil }
                let part = bytes.prefix(RelayFrames.headerBytes - header.count)
                header += part
                bytes = bytes.dropFirst(part.count)
                guard header.count == RelayFrames.headerBytes else { return nil }
                left = header.reduce(0) { $0 << 8 | Int($1) }
                header = []
                guard left <= RelayFrames.maximum else { throw .tooLong(left) }
                isOver = left == 0
            }
            guard bytes.isEmpty == false else { return nil }
            let piece = bytes.prefix(left)
            bytes = bytes.dropFirst(piece.count)
            left -= piece.count
            return piece
        }
    }
}
