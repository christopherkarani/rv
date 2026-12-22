#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVDomain
import RVFileStore
import RVIsolation
import Synchronization

/// One-shot HTTP listener on 127.0.0.1 for the OAuth redirect.
struct MCPLoopbackRedirect: ~Copyable {
    let fd: Int32
    let port: Int

    private init(fd: Int32, port: Int) {
        self.fd = fd
        self.port = port
    }

    deinit { close(fd) }

    static func open() -> MCPLoopbackRedirect? {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        // unsafe: inet_addr reads a literal C string; the local sockaddr_in is rebound to sockaddr only for
        // bind/getsockname, with its own size in `length`.
        address.sin_addr.s_addr = unsafe inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            unsafe $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            unsafe $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { unsafe getsockname(fd, $0, &length) }
        }
        guard bound == 0, listen(fd, 8) == 0, named == 0 else {
            close(fd)
            return nil
        }
        return MCPLoopbackRedirect(fd: fd, port: Int(UInt16(bigEndian: actual.sin_port)))
    }

    /// Query parameters of the `GET /callback` whose state matches; other
    /// requests get 404 and a state mismatch gets 400, and waiting
    /// continues — any local process can knock on the port, so the first
    /// knock must neither consume the sign-in nor leak its descriptor(s).
    func wait(timeout: TimeInterval, state expectedState: String) -> [String: String]? {
        let deadline = Date().addingTimeInterval(timeout)
        var attempts = 0
        while Date() < deadline, attempts < 32 {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = Int32(max(1, min(1000, deadline.timeIntervalSinceNow * 1000)))
            // unsafe: poll reads and writes the local `poller`.
            guard unsafe poll(&poller, 1, remaining) > 0 else { continue }
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { continue }
            attempts += 1
            let parameters = Self.callbackParameters(connection)
            guard let parameters else {
                Self.respond(connection, status: "404 Not Found", text: "Not found")
                close(connection)
                continue
            }
            guard parameters["state"] == expectedState else {
                Self.respond(connection, status: "400 Bad Request", text: "That sign-in link does not match this rv sign-in.")
                close(connection)
                // A knock carrying a code or an error is the browser flow
                // itself, gone wrong: fail fast. A bare knock (a port scan,
                // a stray tab) must not consume the attempt — keep waiting.
                if parameters["code"] != nil || parameters["error"] != nil { return parameters }
                continue
            }
            let failed = parameters["error"] != nil
            Self.respond(
                connection, status: "200 OK",
                text: failed ? "The sign-in was refused. You can close this window." : "rv is signed in. You can close this window.")
            close(connection)
            return parameters
        }
        return nil
    }

    private static func callbackParameters(_ connection: Int32) -> [String: String]? {
        guard let target = requestTarget(connection), let components = URLComponents(string: target),
            components.path == "/callback"
        else { return nil }
        var parameters: [String: String] = [:]
        for item in components.queryItems ?? [] where parameters[item.name] == nil { parameters[item.name] = item.value ?? "" }
        return parameters
    }

    /// The target of a `GET` request line, read within 5 seconds and 8 KiB.
    static func requestTarget(_ connection: Int32) -> String? {
        var bytes: [UInt8] = []
        let deadline = Date().addingTimeInterval(5)
        while bytes.count < 8192, bytes.firstIndex(of: 0x0A) == nil, Date() < deadline {
            var poller = pollfd(fd: connection, events: Int16(POLLIN), revents: 0)
            // unsafe: poll uses the local `poller`; read fills at most chunk.count bytes of the local
            // `chunk`.
            guard unsafe poll(&poller, 1, 200) > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 2048)
            let n = unsafe read(connection, &chunk, chunk.count)
            guard n > 0 else { break }
            bytes += chunk[0..<n]
        }
        guard let end = bytes.firstIndex(of: 0x0A) else { return nil }
        let parts = String(decoding: bytes[..<end], as: UTF8.self).split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return nil }
        return String(parts[1])
    }

    static func respond(_ connection: Int32, status: String, text: String) {
        let body = Array("<!doctype html><title>rv</title><p>\(text)</p>\n".utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let bytes = Array(head.utf8) + body
        // send with MSG_NOSIGNAL: any local process can reach this port and
        // reset before its answer, which a plain write turns into SIGPIPE.
        // unsafe: send is given `bytes`' own pointer and count, inside its closure.
        _ = bytes.withUnsafeBytes { unsafe send(connection, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    }
}
