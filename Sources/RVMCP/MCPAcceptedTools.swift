#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVFileStore

/// The wording of each tool the person's agents go by, day to day (Chris,
/// 21 Dec 2026, `rv mcp` choice 7): the first definition a server the
/// owner approved lists is the accepted one. When the server later lists
/// another, agents keep the accepted wording, calls keep running, and
/// `rv mcp <server> changes` shows the person what is different.
public struct MCPToolAcceptance: Sendable {
    /// server → tool → the accepted definition, as listed (scrubbed).
    public var definitions: [String: [String: JSONValue]]
    /// Keeps what one listing showed (`MCPAcceptedTools.record`).
    public var record: @Sendable (_ server: String, _ fresh: [String: JSONValue], _ changed: [String: JSONValue]) -> Void

    public init(
        definitions: [String: [String: JSONValue]],
        record: @escaping @Sendable (String, [String: JSONValue], [String: JSONValue]) -> Void
    ) {
        self.definitions = definitions
        self.record = record
    }
}

/// `~/.config/rv/mcp-tools-accepted.json` (0600): the accepted definitions
/// and, per tool, the newer one its server lists now. Not signed: it only
/// chooses between two wordings the same approved server sent, and the
/// signed mcp.json still decides which servers and tools run at all. Where
/// a tool call goes to a person (an organization's rule, an mcp.json
/// edited outside rv) this file is not read; the signed pins decide.
public struct MCPAcceptedTools: Sendable {
    public static let fileName = "mcp-tools-accepted.json"
    static let maximumBytes = 8 * 1024 * 1024
    static let maximumToolsPerServer = 512

    public struct Contents: Sendable, Equatable {
        public var accepted: [String: [String: JSONValue]] = [:]
        /// What the server lists now, only where it differs.
        public var newer: [String: [String: JSONValue]] = [:]
        /// When each server's wording was first seen or last taken.
        public var since: [String: Date] = [:]

        public init(
            accepted: [String: [String: JSONValue]] = [:], newer: [String: [String: JSONValue]] = [:], since: [String: Date] = [:]
        ) {
            self.accepted = accepted
            self.newer = newer
            self.since = since
        }
    }

    public var configDirectory: URL

    public init(configDirectory: URL) {
        self.configDirectory = configDirectory
    }

    var fileURL: URL { configDirectory.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// Empty when the file is missing or unusable: the next listing starts
    /// it again.
    public func contents() -> Contents {
        guard case .success(let data?) = OwnerOnlyFile.read(fileURL, maximumBytes: Self.maximumBytes),
            let root = try? JSONValue.parse(data)
        else { return Contents() }
        return Contents(
            accepted: root["accepted"].flatMap(MCPToolPinStore.changedEntries) ?? [:],
            newer: root["newer"].flatMap(MCPToolPinStore.changedEntries) ?? [:],
            since: root["since"]?.objectValue.map { since in
                Dictionary(uniqueKeysWithValues: since.keys.compactMap { name in
                    since[name]?.intValue.map { (name, Date(timeIntervalSince1970: TimeInterval($0))) }
                })
            } ?? [:])
    }

    /// What `rv mcp serve` starts with, bound to this file.
    public func acceptance() -> MCPToolAcceptance {
        MCPToolAcceptance(definitions: contents().accepted, record: { record(server: $0, fresh: $1, changed: $2) })
    }

    /// Tools never seen before are accepted; `changed` ones are kept beside
    /// the accepted wording. A tool in neither is back to its accepted
    /// wording, so it has nothing newer. Writes only when something moved.
    @discardableResult
    public func record(server: String, fresh: [String: JSONValue], changed: [String: JSONValue]) -> Bool {
        update { contents in
            for (tool, definition) in fresh.sorted(by: { $0.key < $1.key })
            where contents.accepted[server]?[tool] == nil && Self.fits(definition) {
                guard (contents.accepted[server]?.count ?? 0) < Self.maximumToolsPerServer else { break }
                contents.accepted[server, default: [:]][tool] = definition
                if contents.since[server] == nil { contents.since[server] = Date() }
            }
            var newer: [String: JSONValue] = [:]
            for (tool, definition) in changed where contents.accepted[server]?[tool].map({ $0 != definition }) == true {
                newer[tool] = Self.fits(definition) ? definition : nil
            }
            contents.newer[server] = newer.isEmpty ? nil : newer
        }
    }

    /// The person took the server's new wording: all of it, or `tools`.
    @discardableResult
    public func takeNewer(server: String, tools: Set<String>? = nil) -> Bool {
        update { contents in
            for (tool, definition) in contents.newer[server] ?? [:] where tools?.contains(tool) != false {
                contents.accepted[server, default: [:]][tool] = definition
                contents.newer[server]?[tool] = nil
            }
            contents.since[server] = Date()
            if contents.newer[server]?.isEmpty == true { contents.newer[server] = nil }
        }
    }

    /// A server that is gone takes its wording with it, so one added later
    /// under the same name starts afresh.
    @discardableResult
    public func forget(server: String) -> Bool {
        update { contents in
            contents.accepted[server] = nil
            contents.newer[server] = nil
            contents.since[server] = nil
        }
    }

    private static func fits(_ definition: JSONValue) -> Bool {
        definition.canonicalText.utf8.count <= MCPToolPinStore.maximumDefinitionBytes
    }

    private func update(_ change: (inout Contents) -> Void) -> Bool {
        MCPFileLock.hold(configDirectory: configDirectory, name: ".mcp-tools-accepted.lock", timeout: 5) {
            let before = contents()
            var after = before
            change(&after)
            guard after != before else { return true }
            var since = JSONObject()
            for (name, date) in after.since.sorted(by: { $0.key < $1.key }) { since[name] = .int(Int(date.timeIntervalSince1970)) }
            let body = JSONValue.object([
                "version": .int(1), "accepted": Self.encode(after.accepted), "newer": Self.encode(after.newer),
                "since": .object(since),
            ])
            let data = Data(body.compactText.utf8)
            return data.count <= Self.maximumBytes && OwnerOnlyFile.write(data, to: fileURL)
        } ?? false
    }

    private static func encode(_ servers: [String: [String: JSONValue]]) -> JSONValue {
        MCPToolPinStore.encodeReview(servers)["changed"] ?? .object([:])
    }
}

/// One writer at a time over a file in rv's config directory.
enum MCPFileLock {
    /// Runs `body` holding `name`'s lock, waiting at most `timeout`. Nil
    /// when the lock was not taken.
    static func hold<T>(configDirectory: URL, name: String, timeout: TimeInterval, _ body: () -> T) -> T? {
        do {
            try FileManager.default.createDirectory(
                at: configDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        // unsafe: open gets the lock path as a C string that lives for the call.
        let lock = unsafe open(
            configDirectory.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return nil }
        defer { close(lock) }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else { return nil }
            usleep(10_000)
        }
        defer { _ = flock(lock, LOCK_UN) }
        return body()
    }
}
