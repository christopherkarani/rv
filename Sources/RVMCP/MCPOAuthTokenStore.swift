#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVFileStore
import RVSecrets

/// Where one server's tokens are.
public enum MCPOAuthTokenPlace: Sendable, Equatable {
    /// The macOS login Keychain.
    case keychain
    /// Linux: the Secret Service keyring.
    case keyring
    /// A 0600 file. `advice` says why they are not in the keyring and what
    /// would put them there; nil where a file is the only place.
    case file(path: String, advice: String?)
}

/// Where `rv mcp connect` keeps tokens: the login Keychain on macOS
/// (`rv.mcp.oauth`, account = server name), and on Linux the Secret Service
/// keyring under the same two names, or an owner-only file per server under
/// `mcp-oauth/` in the rv config directory while no keyring takes them
/// (`MCPOAuthKeyringStore`).
public struct MCPOAuthTokenStore: Sendable {
    public static let keychainService = OwnedKeychainItem.mcpOAuthService
    public static let directoryName = "mcp-oauth"

    public var load: @Sendable (String) -> MCPOAuthTokens?
    public var save: @Sendable (String, MCPOAuthTokens) -> Bool
    /// True when nothing is stored afterwards.
    public var remove: @Sendable (String) -> Bool
    /// Where this server's tokens are; nil when rv holds none.
    public var place: @Sendable (String) -> MCPOAuthTokenPlace?
    /// Runs `body` holding the per-server interprocess lock, so two
    /// `rv mcp serve` processes cannot refresh one rotating token at the
    /// same time (the second refresh reads as token reuse and the family
    /// is revoked). False when the lock could not be taken in time.
    public var withExclusiveLock: @Sendable (String, @Sendable () -> Void) -> Bool

    public init(
        load: @escaping @Sendable (String) -> MCPOAuthTokens?, save: @escaping @Sendable (String, MCPOAuthTokens) -> Bool,
        remove: @escaping @Sendable (String) -> Bool,
        place: @escaping @Sendable (String) -> MCPOAuthTokenPlace? = { _ in nil },
        withExclusiveLock: @escaping @Sendable (String, @Sendable () -> Void) -> Bool = { _, body in body(); return true }
    ) {
        self.load = load
        self.save = save
        self.remove = remove
        self.place = place
        self.withExclusiveLock = withExclusiveLock
    }

    /// flock on `mcp-oauth/.<server>.lock`, bounded past the refresh HTTP
    /// timeout so a peer mid-refresh is waited out, not raced. With one
    /// attempt it runs `body` only when nobody holds the lock now.
    static func interprocessLock(
        configDirectory: URL, attempts: Int = 400
    ) -> @Sendable (String, @Sendable () -> Void) -> Bool {
        { server, body in
            let directory = configDirectory.appendingPathComponent(directoryName, isDirectory: true)
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // unsafe: open/unlink get paths as C strings that live for the call.
            let fd = unsafe open(directory.appendingPathComponent(".\(server).lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            for attempt in 0..<attempts {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    body()
                    _ = flock(fd, LOCK_UN)
                    return true
                }
                if errno != EWOULDBLOCK && errno != EINTR { return false }
                if attempt < attempts - 1 { usleep(100_000) }
            }
            return false
        }
    }

    public static let none = MCPOAuthTokenStore(load: { _ in nil }, save: { _, _ in false }, remove: { _ in true })

    /// `personPresent`: somebody is at this command who can unlock a keyring
    /// that asks for it (`rv mcp connect`). `rv mcp serve` runs under an MCP
    /// host, where a password prompt would come from nowhere.
    public static func live(configDirectory: URL, personPresent: Bool = false) -> MCPOAuthTokenStore {
        #if os(macOS)
        let writer = SecretKeychainWriter.live
        return MCPOAuthTokenStore(
            load: { server in
                guard let value = OwnedKeychain.read(.mcpOAuthTokens(server: server)) else { return nil }
                return MCPOAuthTokens.decode(Data(value.revealed()))
            },
            save: { server, tokens in writer.store(keychainService, server, tokens.encoded()) },
            remove: { server in writer.delete(keychainService, server) },
            place: { _ in .keychain },
            withExclusiveLock: interprocessLock(configDirectory: configDirectory))
        #else
        return MCPOAuthKeyringStore(
            configDirectory: configDirectory, keyring: .live(personPresent: personPresent), personPresent: personPresent
        ).tokenStore
        #endif
    }

    /// `mcp-oauth/<server>.json`.
    static func fileURL(_ server: String, configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent("\(server).json", isDirectory: false)
    }

    public static func file(configDirectory: URL) -> MCPOAuthTokenStore {
        @Sendable func url(_ server: String) -> URL { fileURL(server, configDirectory: configDirectory) }
        return MCPOAuthTokenStore(
            load: { server in
                guard case .success(let data?) = OwnerOnlyFile.read(url(server), maximumBytes: 256 * 1024, confidential: true) else { return nil }
                return MCPOAuthTokens.decode(data)
            },
            save: { server, tokens in
                try? FileManager.default.createDirectory(
                    at: configDirectory.appendingPathComponent(directoryName, isDirectory: true),
                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return OwnerOnlyFile.write(tokens.encoded(), to: url(server))
            },
            // unsafe: unlink gets the path as a C string that lives for the call.
            remove: { server in unsafe unlink(url(server).path) == 0 || errno == ENOENT },
            place: { server in
                isPresent(url(server)) ? .file(path: url(server).path, advice: nil) : nil
            },
            withExclusiveLock: interprocessLock(configDirectory: configDirectory))
    }

    /// Something is at `url`, a dangling link included.
    static func isPresent(_ url: URL) -> Bool {
        var info = stat()
        // unsafe: lstat gets the path as a C string and fills `info`, both of
        // which live for the call.
        return unsafe lstat(url.path, &info) == 0
    }

    /// This store, saying on `log` when a server's tokens are in the keyring
    /// and cannot be read from here: the server then answers 401, which says
    /// nothing about a keyring.
    public func reporting(_ log: @escaping @Sendable (String) -> Void) -> MCPOAuthTokenStore {
        var store = self
        store.load = { [load, place] server in
            if let tokens = load(server) { return tokens }
            if place(server) == .keyring {
                log(
                    "MCP server \(server): its sign-in is in the desktop keyring, and rv could not read it from here. "
                        + "Unlock the keyring, or start this from your desktop session; "
                        + "`rv mcp connect \(server)` signs in again")
            }
            return nil
        }
        return store
    }
}
