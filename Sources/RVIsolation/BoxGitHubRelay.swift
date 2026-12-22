import Foundation

/// gh in the box VM, the relay half (GitHub edge, plan 4.2; decided 2026-12-09: gh uses
/// the GitHub login rv holds, through a stand-in, under rv's GitHub edge
/// rules). Shared with rv-microvm, which runs the Mac side.
///
/// gh cannot be pointed at rv's plain-HTTP gateway, and `HTTPS_PROXY` is a
/// TLS tunnel the gateway never sees inside. gh's `http_unix_socket`
/// setting is the way in: go-gh then dials that socket for every request,
/// TLS ones included, and speaks plain HTTP over it. The box's gh config
/// names ``guestSocket``; Containerization relays it to a Mac socket where
/// rv-microvm reads each request's head, refuses anything not for
/// `api.github.com`, puts the gateway's `/s/<secret>` route in front of the
/// path, and passes the request to rv's gateway. The gateway swaps the
/// stand-in token for the real one and the GitHub edge rules decide.
///
/// Nothing here holds a token: a request without the stand-in, or with
/// another secret's, is refused by the gateway.
package enum BoxGitHubRelay {
    /// The gateway secret gh in the box uses (``BoxGitHubAPI``).
    package static let secretName = "RV_GH_GITHUB"
    /// Where gh in the guest connects (`http_unix_socket`). Under `/run/rv`,
    /// which the box reserves.
    package static let guestSocket = "/run/rv/gh.sock"
    /// The Mac side's socket, in the VM's relay folder.
    package static let hostSocketName = "gh.sock"
    /// The only host the relay passes on.
    package static let apiHost = "api.github.com"
    /// A request head bigger than this is refused (gh's are a few hundred bytes).
    package static let maximumHeadBytes = 64 * 1024

    package static var gatewayPrefix: String { "/s/\(secretName)" }

    /// What to do with the bytes a client sent so far.
    package enum Head: Equatable, Sendable {
        /// The head is not complete yet: read more.
        case incomplete
        /// Send these bytes to the gateway, then copy the rest both ways.
        case forward([UInt8])
        /// Answer with this response and close.
        case refuse([UInt8])
    }

    /// Reads the request head in `buffered` (everything the client sent so
    /// far) and rewrites its request line for the gateway. Fails closed:
    /// anything this cannot read plainly is refused, never passed on.
    package static func rewrite(_ buffered: [UInt8]) -> Head {
        guard let end = headEnd(buffered) else {
            return buffered.count >= maximumHeadBytes
                ? .refuse(response(431, "Request Header Fields Too Large", "The request head is too large for rv's GitHub relay."))
                : .incomplete
        }
        guard end <= maximumHeadBytes else {
            return .refuse(response(431, "Request Header Fields Too Large", "The request head is too large for rv's GitHub relay."))
        }
        let lines = split(Array(buffered[..<end]))
        guard let requestLine = lines.first, let parts = requestParts(requestLine) else {
            return .refuse(response(400, "Bad Request", "gh in the box sent a request rv can't read."))
        }
        var hosts: [String] = []
        for line in lines.dropFirst() {
            // Folded header lines can hide a second Host from this reader.
            guard let first = line.first, first != 32, first != 9, let colon = line.firstIndex(of: 58) else {
                return .refuse(response(400, "Bad Request", "gh in the box sent a header rv can't read."))
            }
            let name = String(decoding: line[..<colon], as: UTF8.self)
            if name.lowercased() == "host" {
                hosts.append(String(decoding: line[(colon + 1)...], as: UTF8.self))
            }
        }
        guard hosts.count == 1, let host = normalizedHost(hosts[0]) else {
            return .refuse(response(400, "Bad Request", "gh in the box sent a request without one plain Host."))
        }
        // Redirects (release and run downloads) land here with their own host.
        guard host == apiHost else {
            return .refuse(response(
                421, "Misdirected Request", "gh in the box reaches \(apiHost) only, not \(host)."))
        }
        let rewritten = "\(parts.method) \(gatewayPrefix)\(parts.target) \(parts.version)"
        return .forward(Array(rewritten.utf8) + Array(buffered[requestLine.count...]))
    }

    /// The index just past `\r\n\r\n`, or nil.
    static func headEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for index in 0...(bytes.count - 4)
        where bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10 {
            return index + 4
        }
        return nil
    }

    /// The head's lines without their `\r\n`, the blank last one dropped.
    static func split(_ head: [UInt8]) -> [[UInt8]] {
        var lines: [[UInt8]] = []
        var current: [UInt8] = []
        var index = 0
        while index < head.count {
            if head[index] == 13, index + 1 < head.count, head[index + 1] == 10 {
                lines.append(current)
                current = []
                index += 2
                continue
            }
            current.append(head[index])
            index += 1
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    /// `METHOD /origin-form-target HTTP/1.x`, with single spaces and only
    /// printable ASCII. An absolute or authority form is refused: gh over
    /// the socket always sends the origin form.
    static func requestParts(_ line: [UInt8]) -> (method: String, target: String, version: String)? {
        let fields = line.split(separator: 32, omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        let method = fields[0], target = fields[1], version = fields[2]
        guard (1...20).contains(method.count), method.allSatisfy({ $0 >= 65 && $0 <= 90 }),
            target.first == 47, target.count <= 8192, target.allSatisfy({ $0 > 32 && $0 < 127 }),
            version.elementsEqual("HTTP/1.1".utf8) || version.elementsEqual("HTTP/1.0".utf8)
        else { return nil }
        return (
            String(decoding: method, as: UTF8.self), String(decoding: target, as: UTF8.self),
            String(decoding: version, as: UTF8.self)
        )
    }

    /// A Host value lower-cased, with `:443` dropped; nil when it holds
    /// anything but a plain name.
    static func normalizedHost(_ raw: String) -> String? {
        var host = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).lowercased()
        if host.hasSuffix(":443") { host.removeLast(4) }
        guard host.isEmpty == false, host.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46 })
        else { return nil }
        return host
    }

    /// A short plain-text answer that closes the connection.
    package static func response(_ status: Int, _ reason: String, _ message: String) -> [UInt8] {
        let body = message + "\n"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        return Array((head + body).utf8)
    }
}
