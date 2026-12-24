import Foundation
import RVIsolationCore
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One request of the page `rv browser` opened.
struct BoxBrowserRequest: Equatable, Sendable {
    static let maximumHeadBytes = 16 * 1024
    static let maximumBodyBytes = 1024 * 1024

    var method: String
    var path: String
    var host: String?
    var origin: String?
    /// The page's session key (`X-Rv-Session`).
    var session: String?
    var body = Data()
    /// `Content-Length`.
    var length = 0

    /// The request line and headers, without the blank line; nil when they
    /// are not a request this server takes.
    init?(head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let words = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard words.count == 3, words[2] == "HTTP/1.1", words[1].hasPrefix("/") else { return nil }
        method = String(words[0])
        path = String(words[1].prefix { $0 != "?" })
        var seen = Set<String>()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "host", "origin", "x-rv-session", "content-length":
                // Said twice, the two halves of a chain could each read their own.
                guard seen.insert(name).inserted else { return nil }
            case "transfer-encoding": return nil
            default: continue
            }
            switch name {
            case "host": host = value
            case "origin": origin = value
            case "x-rv-session": session = value
            default:
                guard let length = Int(value), (0...Self.maximumBodyBytes).contains(length) else { return nil }
                self.length = length
            }
        }
    }
}

/// Reads one connection's requests, on that connection's own thread.
struct BoxBrowserRequests {
    let fd: Int32
    /// Bytes read past the last request.
    private var ahead = Data()

    init(fd: Int32) { self.fd = fd }

    /// The next request, or nil when the connection ended or sent
    /// something else.
    mutating func next() -> BoxBrowserRequest? {
        while true {
            if let blank = ahead.range(of: Data("\r\n\r\n".utf8)) {
                guard var request = BoxBrowserRequest(head: String(decoding: ahead[..<blank.lowerBound], as: UTF8.self)) else { return nil }
                ahead = Data(ahead[blank.upperBound...])
                while ahead.count < request.length { guard more() else { return nil } }
                request.body = Data(ahead.prefix(request.length))
                ahead = Data(ahead.dropFirst(request.length))
                return request
            }
            guard ahead.count <= BoxBrowserRequest.maximumHeadBytes, more() else { return nil }
        }
    }

    /// Returns once the page at the other end is gone.
    mutating func waitUntilGone() {
        while more() { ahead.removeAll() }
    }

    private mutating func more() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            ahead.append(contentsOf: buffer[..<count])
            return true
        }
    }
}

/// The writing side of one connection, which any thread may use. The
/// reading thread closes it, once, so no read is left on a number that has
/// become another file's.
final class BoxBrowserConnection: Sendable {
    /// Nil once closed.
    private struct Line: ~Copyable {
        var file: OwnedDescriptor?
        private var raw: Int32? {
            switch file {
            case .some(let file): file.raw
            case .none: nil
            }
        }

        init(file: consuming OwnedDescriptor) { self.file = consume file }

        func write(_ data: Data) -> Bool {
            guard let raw else { return false }
            do { try FileHandle(fileDescriptor: raw, closeOnDealloc: false).write(contentsOf: data) } catch { return false }
            return true
        }

        func end() { if let raw { _ = shutdown(raw, Int32(SHUT_RDWR)) } }

        mutating func close() {
            end()
            file = nil
        }
    }

    private let line: Mutex<Line>
    let fd: Int32

    private init(_ file: consuming OwnedDescriptor) {
        fd = file.raw
        line = Mutex(Line(file: file))
    }

    /// The next connection; nil once the listener is shut.
    static func next(on listener: Int32) -> BoxBrowserConnection? {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0, errno == EINTR || errno == ECONNABORTED { continue }
            guard let file = OwnedDescriptor(fd) else { return nil }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            // A page that stops reading loses its screen; it never holds up the box.
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            return BoxBrowserConnection(file)
        }
    }

    /// A whole answer; false when it did not go out.
    func reply(_ status: String, type: String? = nil, body: Data = Data(), policy: String? = nil) -> Bool {
        var head = Self.head(status, type: type, policy: policy)
        if status.hasPrefix("204") == false { head += "Content-Length: \(body.count)\r\n" }
        return write(Data((head + "\r\n").utf8) + body)
    }

    /// The start of an answer with no end: one JSON line per message.
    func startStream() {
        write(Data((Self.head("200 OK", type: "application/x-ndjson", policy: nil) + "Connection: close\r\n\r\n").utf8))
    }

    private static func head(_ status: String, type: String?, policy: String?) -> String {
        var lines = [
            "HTTP/1.1 \(status)", "Cache-Control: no-store", "X-Content-Type-Options: nosniff", "Referrer-Policy: no-referrer",
            "X-Frame-Options: DENY", "Cross-Origin-Resource-Policy: same-origin",
        ]
        if let type { lines.append("Content-Type: \(type)") }
        if let policy { lines.append("Content-Security-Policy: \(policy)") }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Half a line is no use to the page, so a write that fails ends the
    /// connection: the reading thread sees that and closes it.
    @discardableResult
    func write(_ data: Data) -> Bool {
        let went = line.withLock { $0.write(data) }
        if went == false { end() }
        return went
    }

    /// Ends it from any thread.
    func end() { line.withLock { $0.end() } }

    /// For the reading thread alone.
    func close() { line.withLock { $0.close() } }
}
