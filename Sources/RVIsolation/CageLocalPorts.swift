import Foundation

/// Box-first plan 7.4: the local ports the Mac cage can reach, listed at
/// start, with databases, debuggers and container or cluster control ports
/// flagged.
///
/// Why a list and not a wall: Seatbelt can only spell `localhost:*` or
/// `localhost:<port>` for a loopback connect, and the cage must reach the
/// ephemeral ports its own servers bind (R2 in
/// docs/security/runtime-boundary.md, "Why loopback-port narrowing is
/// unsound"). So the cage reaches every loopback listener on the Mac, and
/// the honest thing is to say which ones are open when it starts. The
/// micro-VM has no network card: there a port opens only after a yes.
///
/// Pure: parsing, reachability, naming and the summary are values; the one
/// effect (`discover`) runs `netstat` and hands its text here.
public enum CageLocalPorts {
    /// A listening TCP socket as `netstat` shows it.
    public struct Listener: Equatable, Sendable {
        /// The local address part: `127.0.0.1`, `::1`, `*`, `192.168.1.4`.
        public var address: String
        public var port: UInt16

        public init(address: String, port: UInt16) {
            self.address = address
            self.port = port
        }
    }

    /// What a well-known port usually is. Ports are a guess at what
    /// listens, so the words say "usually" in spirit: a name, not a claim.
    public enum Kind: Equatable, Sendable {
        /// A database, cache or message broker: the agent can read and
        /// change data there, and dropping the box can't undo it.
        case database(String)
        /// A debugger or devtools port: it runs code in the process it
        /// debugs, outside the box.
        case debugger(String)
        /// Docker, Kubernetes or a secrets server's API: control of things
        /// outside the box.
        case control(String)
        case other

        public var flagged: Bool { self != .other }

        var label: String? {
            switch self {
            case .database(let name): "\(name), database"
            case .debugger(let name): "\(name), debugger"
            case .control(let name): "\(name), control"
            case .other: nil
            }
        }
    }

    /// Parses `netstat -an -p tcp` (macOS) output: the LISTEN rows only.
    /// Address and port are joined by the last dot (`127.0.0.1.5432`,
    /// `*.3000`, `::1.5432`). Rows it can't read are skipped.
    public static func listeners(netstat text: String) -> [Listener] {
        text.split(whereSeparator: \.isNewline).compactMap { row in
            let fields = row.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 6, fields[0].hasPrefix("tcp"), fields.last == "LISTEN" else { return nil }
            let local = fields[3]
            guard let dot = local.lastIndex(of: ".") else { return nil }
            let address = String(local[..<dot])
            guard address.isEmpty == false, let port = UInt16(local[local.index(after: dot)...]), port > 0 else {
                return nil
            }
            return Listener(address: address, port: port)
        }
    }

    /// Whether a connect to loopback reaches this listener. The cage may
    /// connect to `localhost` only (`SeatbeltProfile`), so a listener bound
    /// to a LAN address alone is out of reach, and one bound to loopback or
    /// to every address is in reach.
    public static func reachableFromLoopback(_ listener: Listener) -> Bool {
        let address = listener.address.lowercased()
        if ["*", "0.0.0.0", "::", "::1", "localhost"].contains(address) { return true }
        if address.hasPrefix("127.") { return true }
        // IPv4-mapped loopback, as some stacks print it.
        return address.hasPrefix("::ffff:127.")
    }

    /// The distinct reachable ports, ascending, without `excluding` (rv's
    /// own proxy and gateway ports, when the caller knows them).
    public static func reachablePorts(_ listeners: [Listener], excluding: Set<UInt16> = []) -> [UInt16] {
        Array(Set(listeners.filter(reachableFromLoopback).map(\.port)).subtracting(excluding)).sorted()
    }

    /// The usual owner of a well-known port.
    public static func kind(of port: UInt16) -> Kind {
        if let name = databases[port] { return .database(name) }
        if let name = debuggers[port] { return .debugger(name) }
        if let name = controls[port] { return .control(name) }
        return .other
    }

    /// What the start line says, or nil when nothing listens.
    public struct Summary: Equatable, Sendable {
        /// True when a database, debugger or control port is open.
        public var flagged: Bool
        /// `the cage reaches 3 ports on this Mac: 5432 (PostgreSQL, database), 3000, 8080`
        public var text: String
    }

    /// One line. Flagged ports come first and are always named; plain ones
    /// fill up to `limit`, then "and N more".
    public static func summary(ports: [UInt16], limit: Int = 5) -> Summary? {
        guard ports.isEmpty == false else { return nil }
        let unique = Array(Set(ports)).sorted()
        let flagged = unique.filter { kind(of: $0).flagged }
        let plain = unique.filter { kind(of: $0).flagged == false }
        let room = max(limit - flagged.count, 0)
        let shown = flagged + plain.prefix(room)
        let words = shown.map { port in
            kind(of: port).label.map { "\(port) (\($0))" } ?? "\(port)"
        }
        var text = "the cage reaches \(unique.count) \(unique.count == 1 ? "port" : "ports") on this Mac: "
            + words.joined(separator: ", ")
        let hidden = unique.count - shown.count
        if hidden > 0 { text += " and \(hidden) more" }
        return Summary(flagged: flagged.isEmpty == false, text: text)
    }

    // MARK: Well-known ports

    static let databases: [UInt16: String] = [
        1433: "SQL Server", 1521: "Oracle", 3306: "MySQL", 33060: "MySQL",
        5432: "PostgreSQL", 5433: "PostgreSQL", 54322: "PostgreSQL",
        5984: "CouchDB", 6379: "Redis", 6380: "Redis", 6333: "Qdrant",
        7474: "Neo4j", 7687: "Neo4j", 8086: "InfluxDB", 8123: "ClickHouse",
        8529: "ArangoDB", 9042: "Cassandra", 9092: "Kafka", 9200: "Elasticsearch",
        11211: "Memcached", 19530: "Milvus", 26257: "CockroachDB",
        27017: "MongoDB", 27018: "MongoDB", 28015: "RethinkDB", 5672: "RabbitMQ",
    ]

    static let debuggers: [UInt16: String] = [
        2345: "Delve", 5005: "Java debugger", 5678: "debugpy", 5858: "Node debugger",
        9222: "Chrome DevTools", 9229: "Node inspector", 9230: "Node inspector",
    ]

    static let controls: [UInt16: String] = [
        2375: "Docker API", 2376: "Docker API", 6443: "Kubernetes API",
        8001: "kubectl proxy", 8200: "Vault", 10250: "kubelet",
    ]
}

#if os(macOS)
extension CageLocalPorts {
    /// The reachable ports right now, from `netstat -an -p tcp` (it lists
    /// every user's listeners without root). Nil when netstat can't run;
    /// the start line then says nothing rather than guess.
    public static func discover(excluding: Set<UInt16> = []) -> [UInt16]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        process.arguments = ["-an", "-p", "tcp"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        return reachablePorts(listeners(netstat: text), excluding: excluding)
    }
}
#endif
