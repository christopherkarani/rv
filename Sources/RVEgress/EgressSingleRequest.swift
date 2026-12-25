import Foundation

/// The one request a plain-HTTP connection through the proxy may carry.
///
/// The proxy admits a request once and then copies bytes, so anything after
/// that request's body would reach the first server unchecked: a request for
/// another host, still carrying the client's proxy credential. The header is
/// rewritten to end the connection after one exchange, and only the body it
/// announces is forwarded. Clients open a new connection for the next
/// request, and that one is admitted on its own.
struct EgressSingleRequest: Sendable {
    /// The header to send upstream, `Connection: close` included.
    let header: String
    var body: Body

    /// Fields that manage one connection. They are the proxy's to set. An
    /// `Upgrade` is dropped too: a protocol switch needs CONNECT.
    private static let connectionFields: Set<String> = [
        "connection", "proxy-connection", "keep-alive", "upgrade", "http2-settings",
    ]

    /// Nil when the body's end is not certain: conflicting, repeated,
    /// folded, or unknown framing, or a bare CR or LF in the header.
    /// `header` is one block through its blank line.
    init?(header: String) {
        let utf8 = Array(header.utf8)
        for index in utf8.indices {
            if utf8[index] == 13 {
                guard index + 1 < utf8.count, utf8[index + 1] == 10 else { return nil }
            } else if utf8[index] == 10 {
                guard index > 0, utf8[index - 1] == 13 else { return nil }
            }
        }
        var lines = header.components(separatedBy: "\r\n")
        guard lines.count >= 3, lines.suffix(2) == ["", ""] else { return nil }
        lines.removeLast(2)
        var kept = [lines.removeFirst()]
        var lengths: [String] = []
        var codings: [String] = []
        var name = ""
        for line in lines {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard name != "content-length", name != "transfer-encoding" else { return nil }
            } else {
                let raw = String(line.prefix { $0 != ":" })
                name = raw.trimmingCharacters(in: .whitespaces).lowercased()
                let value = line.dropFirst(raw.count + 1).trimmingCharacters(in: .whitespaces)
                if name == "content-length" || name == "transfer-encoding" {
                    // A space before the colon is read differently by each server.
                    guard raw.lowercased() == name else { return nil }
                    if name == "content-length" { lengths.append(value) } else { codings.append(value.lowercased()) }
                }
            }
            if Self.connectionFields.contains(name) == false { kept.append(line) }
        }
        if codings.isEmpty == false {
            guard codings == ["chunked"], lengths.isEmpty else { return nil }
            body = .chunked
        } else if let length = lengths.first {
            guard lengths.count == 1, length.isEmpty == false, length.utf8.allSatisfy({ (48...57).contains($0) }),
                let bytes = Int(length)
            else { return nil }
            body = Body(length: bytes)
        } else {
            body = Body(length: 0)
        }
        self.header = (kept + ["Connection: close", "", ""]).joined(separator: "\r\n")
    }

    /// Finds the end of a request body as its bytes arrive.
    struct Body: Sendable, Equatable {
        private enum State: Equatable {
            /// Bytes left of a `Content-Length` body.
            case counted(Int)
            case sizeLine([UInt8])
            case data(Int)
            /// The CR LF after a chunk's data.
            case dataEnd(sawCR: Bool)
            case trailer([UInt8])
            case done
        }

        /// Longest chunk-size or trailer line.
        private static let maximumLine = 8_192
        private var state: State

        init(length: Int) { state = length == 0 ? .done : .counted(length) }

        static let chunked = Body(state: .sizeLine([]))

        private init(state: State) { self.state = state }

        var isComplete: Bool { state == .done }

        /// How many leading bytes of `bytes` belong to the body. Nil when
        /// the chunk framing is broken.
        mutating func take(_ bytes: [UInt8]) -> Int? {
            var index = 0
            while index < bytes.count {
                switch state {
                case .done:
                    return index
                case .counted(let left):
                    let step = min(left, bytes.count - index)
                    index += step
                    state = step == left ? .done : .counted(left - step)
                case .data(let left):
                    let step = min(left, bytes.count - index)
                    index += step
                    state = step == left ? .dataEnd(sawCR: false) : .data(left - step)
                case .dataEnd(let sawCR):
                    guard bytes[index] == (sawCR ? 10 : 13) else { return nil }
                    state = sawCR ? .sizeLine([]) : .dataEnd(sawCR: true)
                    index += 1
                case .sizeLine(var line):
                    guard let ended = Self.append(bytes, &index, to: &line) else { return nil }
                    guard ended else {
                        state = .sizeLine(line)
                        continue
                    }
                    guard let size = Self.chunkSize(line) else { return nil }
                    state = size == 0 ? .trailer([]) : .data(size)
                case .trailer(var line):
                    guard let ended = Self.append(bytes, &index, to: &line) else { return nil }
                    if ended {
                        state = line.isEmpty ? .done : .trailer([])
                    } else {
                        state = .trailer(line)
                    }
                }
            }
            return index
        }

        /// Reads into `line` up to CR LF, which is not kept. True when the
        /// line ended, nil for a bare CR or LF or a line that is too long.
        private static func append(_ bytes: [UInt8], _ index: inout Int, to line: inout [UInt8]) -> Bool? {
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if line.last == 13 {
                    guard byte == 10 else { return nil }
                    line.removeLast()
                    return true
                }
                guard byte != 10, line.count < maximumLine else { return nil }
                line.append(byte)
            }
            return false
        }

        /// The size of a chunk-size line, any `;` extension ignored.
        private static func chunkSize(_ line: [UInt8]) -> Int? {
            let digits = line.prefix { $0 != 59 && $0 != 32 && $0 != 9 }
            let rest = line[digits.endIndex...].drop { $0 == 32 || $0 == 9 }
            guard rest.isEmpty || rest.first == 59, (1...15).contains(digits.count) else { return nil }
            var size = 0
            for digit in digits {
                switch digit {
                case 48...57: size = size << 4 | Int(digit - 48)
                case 65...70: size = size << 4 | Int(digit - 55)
                case 97...102: size = size << 4 | Int(digit - 87)
                default: return nil
                }
            }
            return size
        }
    }
}

/// Where one plain-HTTP relay stands, shared by its two copy directions.
struct EgressSingleRequestRelay: Sendable {
    var body: EgressSingleRequest.Body
    /// The client sent more than its one request; the rest was dropped.
    private(set) var droppedMore = false

    init(body: EgressSingleRequest.Body) { self.body = body }

    /// Cuts `chunk` to what belongs to the request. False ends the relay.
    mutating func trim(_ chunk: inout [UInt8]) -> Bool {
        guard let count = body.take(chunk) else { return false }
        if count < chunk.count {
            // Some old clients end a body with a stray CR LF.
            if chunk[count...].contains(where: { $0 != 13 && $0 != 10 }) { droppedMore = true }
            chunk.removeLast(chunk.count - count)
        }
        return true
    }
}
