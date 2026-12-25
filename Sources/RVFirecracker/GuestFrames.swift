/// The wire between the host and `rv-guest-init` in a Linux box, whose
/// format is at the top of `Sources/rv-guest-init/rv_guest_init.c`: one type
/// byte, a 4-byte big-endian length, that many bytes.
///
/// What the guest sends is untrusted: an agent that broke out of its user
/// inside the VM can write any of it. A frame of an unknown type, of a
/// wrong length or out of its place ends the command as failed.
package enum GuestWire {
    /// `RV_GUEST_PORT`.
    package static let port: UInt32 = 29302
    /// `RV_FRAME_MAX`, both ways.
    package static let maxPayload = 1 << 20
    /// `RV_WORDS_MAX`: arguments, and environment entries.
    package static let maxWords = 4096
    /// `RV_REQUEST_MAX`: everything a request carries.
    package static let maxRequestBytes = 4 << 20
    /// Stdin sent and not yet taken stays under this (`RV_STDIN_MAX` is
    /// twice it), so the guest always reads and a signal always arrives.
    package static let stdinWindow = 1 << 20
    package static let stdinChunk = 32 * 1024

    static func frame(_ type: Character, _ payload: [UInt8] = []) -> [UInt8] {
        let count = UInt32(payload.count)
        return [type.asciiValue ?? 0] + bigEndian(count) + payload
    }

    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
    }

    static func size(columns: UInt16, rows: UInt16) -> [UInt8] {
        [UInt8(rows >> 8), UInt8(rows & 0xff), UInt8(columns >> 8), UInt8(columns & 0xff)]
    }
}

/// A command as the guest is asked for it.
package struct GuestRequest: Equatable, Sendable {
    package var arguments: [String]
    package var environment: [String]
    package var directory: String
    package var user: String
    package var terminal: Bool

    package init(
        arguments: [String], environment: [String], directory: String = "/", user: String, terminal: Bool = false
    ) {
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
        self.user = user
        self.terminal = terminal
    }

    /// Before its run says how big its terminal is.
    static let firstSize: (columns: UInt16, rows: UInt16) = (80, 24)

    /// The request's frames, `go` last. Refuses what the guest would, so
    /// the reason is known here.
    package func encoded() throws(GuestChannelError) -> [UInt8] {
        guard let executable = arguments.first, executable.hasPrefix("/") else { throw .badRequest("the command must be an absolute path") }
        guard arguments.count <= GuestWire.maxWords, environment.count <= GuestWire.maxWords else {
            throw .badRequest("too many arguments or environment entries")
        }
        let words = arguments + environment + [directory, user]
        guard words.allSatisfy({ $0.utf8.contains(0) == false }) else { throw .badRequest("the request holds a NUL byte") }
        guard words.allSatisfy({ $0.utf8.count <= GuestWire.maxPayload }),
            words.reduce(0, { $0 + $1.utf8.count }) + 4 <= GuestWire.maxRequestBytes
        else { throw .badRequest("the request is too large") }
        var bytes: [UInt8] = []
        for word in arguments { bytes += GuestWire.frame("A", Array(word.utf8)) }
        for entry in environment { bytes += GuestWire.frame("E", Array(entry.utf8)) }
        bytes += GuestWire.frame("D", Array(directory.utf8))
        bytes += GuestWire.frame("U", Array(user.utf8))
        if terminal {
            bytes += GuestWire.frame("T", GuestWire.size(columns: Self.firstSize.columns, rows: Self.firstSize.rows))
        }
        return bytes + GuestWire.frame("G")
    }
}

/// What the guest says about one command.
package enum GuestFrame: Equatable, Sendable {
    case running
    case output([UInt8])
    case errors([UInt8])
    /// Stdin bytes taken since the last one.
    case taken(Int)
    case ended(UInt8)
    case refused([UInt8])
}

/// Why a command's bytes stopped making sense, or never came.
package enum GuestChannelError: Error, Equatable, Sendable, CustomStringConvertible {
    case badRequest(String)
    /// Nobody answers on the VM's socket: it is not up, or gone.
    case notAnswering(String)
    /// The guest says nothing ran, and why.
    case refused(String)
    /// The connection ended before the command did.
    case lost
    /// Its output could not be handed on.
    case outputLost
    case unknownFrame(UInt8)
    case frameTooLarge(Int)
    case badLength(type: UInt8, length: Int)
    case outOfPlace(UInt8)

    package var description: String {
        switch self {
        case .badRequest(let why): why
        case .notAnswering(let why): "the box VM does not answer: \(why)"
        case .refused(let why): why
        case .lost: "the box VM ended the connection before the command ended"
        case .outputLost: "the command's output could not be written"
        case .unknownFrame(let type): "the box VM sent an unknown frame (\(type))"
        case .frameTooLarge(let length): "the box VM sent a frame of \(length) bytes"
        case .badLength(let type, let length): "the box VM sent a frame of type \(type) with \(length) bytes"
        case .outOfPlace(let type): "the box VM sent a frame of type \(type) out of its place"
        }
    }
}

/// Takes one command's frames out of a byte stream. Holds at most one
/// frame and the last read. After an error it takes nothing more.
package struct GuestFrameDecoder: Equatable, Sendable {
    private var buffer: [UInt8] = []
    private var start = 0
    private var failure: GuestChannelError?

    package init() {}

    /// Bytes held.
    package var held: Int { buffer.count - start }

    package mutating func feed(_ bytes: ArraySlice<UInt8>) {
        guard failure == nil else { return }
        if start > 0 {
            buffer.removeFirst(start)
            start = 0
        }
        buffer += bytes
    }

    /// The next whole frame, nil when more bytes are needed.
    package mutating func next() throws(GuestChannelError) -> GuestFrame? {
        if let failure { throw failure }
        do {
            return try take()
        } catch {
            failure = error
            buffer = []
            start = 0
            throw error
        }
    }

    private mutating func take() throws(GuestChannelError) -> GuestFrame? {
        guard held >= 5 else { return nil }
        let type = buffer[start]
        let length = Self.word(buffer[(start + 1)..<(start + 5)])
        // Checked before the payload arrives: a bad header holds nothing up.
        switch type {
        case UInt8(ascii: "R"): guard length == 0 else { throw .badLength(type: type, length: length) }
        case UInt8(ascii: "K"): guard length == 4 else { throw .badLength(type: type, length: length) }
        case UInt8(ascii: "Q"): guard length == 1 else { throw .badLength(type: type, length: length) }
        case UInt8(ascii: "O"), UInt8(ascii: "X"), UInt8(ascii: "F"):
            guard length <= GuestWire.maxPayload else { throw .frameTooLarge(length) }
        default: throw .unknownFrame(type)
        }
        guard held >= 5 + length else { return nil }
        let payload = buffer[(start + 5)..<(start + 5 + length)]
        start += 5 + length
        switch type {
        case UInt8(ascii: "R"): return .running
        case UInt8(ascii: "K"): return .taken(Self.word(payload))
        case UInt8(ascii: "Q"): return .ended(payload[payload.startIndex])
        case UInt8(ascii: "O"): return .output(Array(payload))
        case UInt8(ascii: "X"): return .errors(Array(payload))
        default: return .refused(Array(payload))
        }
    }

    private static func word(_ bytes: ArraySlice<UInt8>) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }
}

/// One command's life as its frames tell it: asked for, running, over.
/// Every frame is checked against it.
package struct GuestCommandState: Equatable, Sendable {
    package enum Phase: Equatable, Sendable {
        case asked
        case running
        case over
    }

    package private(set) var phase = Phase.asked
    /// Stdin bytes sent and not yet taken.
    package private(set) var outstanding = 0

    package init() {}

    /// How many of `wanted` stdin bytes may go now; counts them as sent.
    package mutating func send(_ wanted: Int) -> Int {
        guard phase == .running else { return 0 }
        let count = min(max(0, wanted), GuestWire.stdinWindow - outstanding)
        outstanding += count
        return count
    }

    package mutating func take(_ frame: GuestFrame) throws(GuestChannelError) {
        switch (phase, frame) {
        case (.asked, .running): phase = .running
        // The child says on stderr why its exec failed, then its status.
        case (.asked, .errors), (.running, .output), (.running, .errors): break
        case (.asked, .ended), (.running, .ended), (.asked, .refused): phase = .over
        case (.running, .taken(let count)):
            guard count <= outstanding else { throw .outOfPlace(UInt8(ascii: "K")) }
            outstanding -= count
        case (_, .running): throw .outOfPlace(UInt8(ascii: "R"))
        case (_, .output): throw .outOfPlace(UInt8(ascii: "O"))
        case (_, .errors): throw .outOfPlace(UInt8(ascii: "X"))
        case (_, .taken): throw .outOfPlace(UInt8(ascii: "K"))
        case (_, .ended): throw .outOfPlace(UInt8(ascii: "Q"))
        case (_, .refused): throw .outOfPlace(UInt8(ascii: "F"))
        }
    }
}
