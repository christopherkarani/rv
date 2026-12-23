import Foundation
import RVDomain
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The page `rv browser` opens in the person's own browser: a small HTTP
/// server on 127.0.0.1 that shows the box browser's screen and sends the
/// person's clicks and keys back.
///
/// Other programs and web pages on this Mac can reach the port too, so:
/// - the address rv opens ends in a one-time key after `#`, which no
///   server or referrer sees. The page trades it for a session key kept in
///   that tab alone; a second try with it gets nothing.
/// - every request names that session key in a header, which no other
///   site's page can send, and the `Host` must be this address (so no
///   website name can be pointed at it).
/// - the page may say only what a person does there
///   (``BoxBrowserWindowRules/lines(_:)``); it cannot share or forget a login.
package final class BoxBrowserWindow: Sendable {
    package enum Event: Equatable, Sendable {
        /// The first page is showing.
        case opened
        /// The last page closed and none came back (a reload does).
        case closed
        /// One message from the person, ready for the box.
        case said(Data)
    }

    private struct State {
        var key: String?
        var session = ""
        var pages: [Int: BoxBrowserConnection] = [:]
        /// Pages ever opened: the newest one's number.
        var next = 0
        var connections = 0
        /// The newest of each, for a page that opens or reloads.
        var latest: [String: Data] = [:]

        mutating func takesConnection() -> Bool {
            guard connections < BoxBrowserWindow.mostConnections else { return false }
            connections += 1
            return true
        }

        /// The one-time key, which goes with its first use.
        mutating func trades(_ given: String) -> Bool {
            guard let key, BoxBrowserWindowRules.same(key, given) else { return false }
            self.key = nil
            return true
        }

        mutating func add(_ page: BoxBrowserConnection) -> (id: Int, latest: [Data]) {
            next += 1
            pages[next] = page
            return (next, ["state", "frame"].compactMap { latest[$0] })
        }

        /// Keeps a line a later page needs, and names the pages open now.
        mutating func keep(_ line: Data, kind: String) -> [BoxBrowserConnection] {
            if kind == "frame" || kind == "state" { latest[kind] = line }
            return Array(pages.values)
        }
    }

    static let graceSeconds = 3.0
    static let mostConnections = 64

    package let port: Int
    private let listener: Int32
    private let state: Mutex<State>
    private let happened: @Sendable (Event) -> Void

    /// Nil when no port could be opened.
    package init?(happened: @escaping @Sendable (Event) -> Void) {
        guard let (fd, port) = SecretRunLoopback.listen(backlog: 16) else { return nil }
        // A page that closes while rv writes to it is an ending, not a crash.
        signal(SIGPIPE, SIG_IGN)
        listener = fd
        self.port = Int(port)
        self.happened = happened
        state = Mutex(State(key: Self.newKey(), session: Self.newKey()))
        Thread.detachNewThread { [self] in accept() }
    }

    /// The address to open, once.
    package var address: URL? {
        state.withLock { $0.key }.flatMap { URL(string: "http://127.0.0.1:\(port)/#\($0)") }
    }

    /// Shows one line from the box. Pictures and the state are kept for a
    /// page that opens later.
    package func show(_ line: Data) {
        guard let kind = BoxBrowserWindowRules.kind(line) else { return }
        let pages = state.withLock { $0.keep(line, kind: kind) }
        for page in pages { page.write(line + Data([0x0a])) }
    }

    package func close() {
        shutdown(listener, Int32(SHUT_RDWR))
        for page in state.withLock({ Array($0.pages.values) }) { page.end() }
    }

    private static func newKey() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<24).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    // MARK: Serving

    private func accept() {
        while let connection = BoxBrowserConnection.next(on: listener) {
            guard state.withLock({ $0.takesConnection() }) else {
                connection.close()
                continue
            }
            Thread.detachNewThread { [self] in
                var requests = BoxBrowserRequests(fd: connection.fd)
                while let request = requests.next(), answer(request, on: connection, &requests) {}
                connection.close()
                state.withLock { $0.connections -= 1 }
            }
        }
        _ = closeListener(listener)
    }

    /// Answers one request; false when the connection is done.
    private func answer(_ request: BoxBrowserRequest, on connection: BoxBrowserConnection, _ requests: inout BoxBrowserRequests) -> Bool {
        guard request.host == "127.0.0.1:\(port)", request.origin == nil || request.origin == "http://127.0.0.1:\(port)" else {
            return connection.reply("403 Forbidden")
        }
        let session = state.withLock { $0.session }
        switch (request.method, request.path) {
        case ("GET", "/"):
            let nonce = Self.newKey()
            return connection.reply(
                "200 OK", type: "text/html; charset=utf-8", body: Data(BoxBrowserPage.html(nonce: nonce).utf8),
                policy: BoxBrowserPage.policy(nonce: nonce))
        case ("POST", "/start"):
            let given = String(decoding: request.body, as: UTF8.self)
            let fits = state.withLock { $0.trades(given) }
            return fits ? connection.reply("200 OK", type: "text/plain", body: Data(session.utf8)) : connection.reply("403 Forbidden")
        case ("GET", "/screen") where BoxBrowserWindowRules.same(session, request.session):
            watch(connection, &requests)
            return false
        case ("POST", "/say") where BoxBrowserWindowRules.same(session, request.session):
            for line in BoxBrowserWindowRules.lines(request.body) { happened(.said(line)) }
            return connection.reply("204 No Content")
        case (_, "/screen"), (_, "/say"):
            return connection.reply("403 Forbidden")
        default:
            return connection.reply("404 Not Found")
        }
    }

    /// Streams the screen to one page until it goes away.
    private func watch(_ connection: BoxBrowserConnection, _ requests: inout BoxBrowserRequests) {
        connection.startStream()
        // Written before a newer picture can go out, or the old one would stay up.
        let id = state.withLock { state in
            let (id, latest) = state.add(connection)
            for line in latest { connection.write(line + Data([0x0a])) }
            return id
        }
        if id == 1 { happened(.opened) }
        requests.waitUntilGone()
        state.withLock { $0.pages[id] = nil }
        // A reload comes back at once; a closed tab does not.
        Thread.sleep(forTimeInterval: Self.graceSeconds)
        if state.withLock({ $0.pages.isEmpty && $0.next == id }) { happened(.closed) }
    }
}

/// What the page may say and what it is told. Pure.
enum BoxBrowserWindowRules {
    /// The box's messages a page shows; the rest (`shared`, `keep`) are
    /// the terminal's.
    private static let shown = ["frame", "state", "row", "point", "dialog", "error", "unsigned", "shared", "unshared"]
    /// What a person can do in the window. Sharing and forgetting are typed
    /// in the terminal.
    private static let said: Set<String> = [
        "seen", "take", "give", "done", "cancel", "mouse", "wheel", "key", "text", "open", "back", "answer",
    ]
    static let mostMessages = 256

    /// A line's kind by how it starts: pictures are too large to read twice.
    static func kind(_ line: Data) -> String? {
        shown.first { line.starts(with: Data("{\"\($0)\"".utf8)) }
    }

    /// The messages in one post, each a line of its own again; those a
    /// person can't send are dropped.
    static func lines(_ body: Data) -> [Data] {
        guard let messages = try? JSONDecoder().decode(JSONValue.self, from: body).asArray else { return [] }
        return messages.prefix(mostMessages).compactMap { message in
            guard let does = message["do"]?.string, said.contains(does) else { return nil }
            return try? JSONEncoder().encode(message)
        }
    }

    static func same(_ lhs: String, _ rhs: String?) -> Bool {
        let (a, b) = (Array(lhs.utf8), Array((rhs ?? "").utf8))
        guard a.isEmpty == false, a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// `close(2)`, by a name no method here hides.
private func closeListener(_ fd: Int32) -> Int32 { close(fd) }
