import Foundation
import RVFileStore
import RVSecrets

/// The desktop keyring as `MCPOAuthKeyringStore` uses it.
struct MCPOAuthKeyring: Sendable {
    /// Why no keyring can be tried from here; nil when one can be.
    var unreachable: @Sendable () -> String?
    /// It takes a value now without asking the person anything.
    var isOpen: @Sendable () -> Bool
    /// The bytes kept for this server; nil when absent, locked or out of reach.
    var read: @Sendable (_ server: String) -> Data?
    var write: @Sendable (_ server: String, _ tokens: Data) -> Bool
    /// True only when the item is known to be gone.
    var delete: @Sendable (_ server: String) -> Bool

    /// The Secret Service through `secret-tool` (`SecretServiceTool`).
    static func live(personPresent: Bool) -> MCPOAuthKeyring {
        let service = MCPOAuthTokenStore.keychainService
        return MCPOAuthKeyring(
            unreachable: { MCPOAuthTokenStore.keyringAdvice(SecretServiceTool.availability()) },
            isOpen: { SecretServiceTool.takesValuesUnasked() },
            read: { server in OwnedKeychain.read(.mcpOAuthTokens(server: server)).map { Data($0.revealed()) } },
            write: { server, tokens in
                SecretServiceTool.store(
                    service: service, account: server, value: tokens,
                    timeout: personPresent ? SecretServiceTool.storeTimeout : SecretServiceTool.unattendedStoreTimeout)
            },
            // `SecretServiceTool.delete` takes a missing secret-tool for
            // "never stored anything". Here a marker says that rv did.
            delete: { server in
                guard case .available = SecretServiceTool.availability() else { return false }
                return SecretServiceTool.delete(service: service, account: server)
            })
    }
}

/// Linux: tokens in the desktop keyring, or in `mcp-oauth/<server>.json`
/// while no keyring takes them.
///
/// - The file is the newest copy whenever it is there: rv deletes it only
///   after the keyring took the same bytes and gave them back.
/// - `mcp-oauth/.<server>.keyring` is made before tokens first go to the
///   keyring and goes when the item is known to be gone. Without it rv never
///   asks the keyring about a server, which would start one, and uninstall
///   knows from it which items are rv's.
/// - Tokens an older rv, or a session without a keyring, left in a file move
///   the next time they are read, but only into a keyring that is open:
///   nobody is there to answer a password prompt.
struct MCPOAuthKeyringStore: Sendable {
    let configDirectory: URL
    let keyring: MCPOAuthKeyring
    let personPresent: Bool
    private let file: MCPOAuthTokenStore

    init(configDirectory: URL, keyring: MCPOAuthKeyring, personPresent: Bool) {
        self.configDirectory = configDirectory
        self.keyring = keyring
        self.personPresent = personPresent
        file = .file(configDirectory: configDirectory)
    }

    var tokenStore: MCPOAuthTokenStore {
        MCPOAuthTokenStore(
            load: load, save: save, remove: remove, place: place,
            withExclusiveLock: MCPOAuthTokenStore.interprocessLock(configDirectory: configDirectory))
    }

    // MARK: - What the store does

    private func load(_ server: String) -> MCPOAuthTokens? {
        if hasFile(server), keyring.isOpen() {
            // Not waiting for the lock: a peer that holds it is saving newer
            // tokens, and a refresh holds it around this very call.
            _ = MCPOAuthTokenStore.interprocessLock(configDirectory: configDirectory, attempts: 1)(server) {
                if let tokens = file.load(server), keep(server, tokens) { _ = file.remove(server) }
            }
        }
        if let tokens = file.load(server) { return tokens }
        // Looked at after the read: a peer may have moved the file just now.
        // One that is there and cannot be read still counts for the server.
        guard hasFile(server) == false, isMarked(server), let data = keyring.read(server) else { return nil }
        return MCPOAuthTokens.decode(data)
    }

    /// The caller holds the server's lock.
    private func save(_ server: String, _ tokens: MCPOAuthTokens) -> Bool {
        guard hasFile(server) else { return keep(server, tokens) || file.save(server, tokens) }
        // The file first: a keyring that hangs must not cost a token that
        // has just replaced the last one.
        let written = file.save(server, tokens)
        if written, personPresent == false, keyring.isOpen() == false { return true }
        // A file that cannot be removed still holds the last tokens unless
        // it was written, and it is the copy that counts.
        return (keep(server, tokens) && file.remove(server)) || written
    }

    private func remove(_ server: String) -> Bool {
        let fileGone = file.remove(server)
        guard isMarked(server) else { return fileGone }
        guard keyring.delete(server) else { return false }
        return unmark(server) && fileGone
    }

    private func place(_ server: String) -> MCPOAuthTokenPlace? {
        if hasFile(server) {
            return .file(
                path: MCPOAuthTokenStore.fileURL(server, configDirectory: configDirectory).path,
                advice: keyring.unreachable() ?? MCPOAuthTokenStore.closedKeyringAdvice)
        }
        return isMarked(server) ? .keyring : nil
    }

    // MARK: - The keyring's copy

    /// Puts the tokens in the keyring and reads them back. True only when it
    /// holds exactly these.
    private func keep(_ server: String, _ tokens: MCPOAuthTokens) -> Bool {
        guard keyring.unreachable() == nil else { return false }
        let wasMarked = isMarked(server)
        guard wasMarked || OwnerOnlyFile.write(Data(), to: marker(server)) else { return false }
        let data = tokens.encoded()
        if keyring.write(server, data), keyring.read(server) == data { return true }
        // A write that failed may still have left something. Only a keyring
        // that says there is nothing takes the marker away again.
        if wasMarked == false, keyring.delete(server) { _ = unmark(server) }
        return false
    }

    private func marker(_ server: String) -> URL {
        configDirectory.appendingPathComponent(MCPOAuthTokenStore.directoryName, isDirectory: true)
            .appendingPathComponent(".\(server)\(MCPOAuthTokenStore.keyringMarkerSuffix)", isDirectory: false)
    }

    private func isMarked(_ server: String) -> Bool { MCPOAuthTokenStore.isPresent(marker(server)) }

    private func unmark(_ server: String) -> Bool {
        try? FileManager.default.removeItem(at: marker(server))
        return isMarked(server) == false
    }

    private func hasFile(_ server: String) -> Bool {
        MCPOAuthTokenStore.isPresent(MCPOAuthTokenStore.fileURL(server, configDirectory: configDirectory))
    }
}

extension MCPOAuthTokenStore {
    /// `mcp-oauth/.<server>` + this: the server's tokens may be in the keyring.
    package static let keyringMarkerSuffix = ".keyring"

    /// What a person can do about tokens that are in a file because no
    /// keyring can be tried; nil when one can be.
    package static func keyringAdvice(_ availability: SecretServiceTool.Availability) -> String? {
        switch availability {
        case .available: nil
        case .missingTool:
            "install \(SecretServiceTool.packageName) and a keyring such as gnome-keyring, and rv keeps them there"
        case .noSessionBus:
            "there is no desktop session here, so rv can't reach a keyring"
        }
    }

    /// The same, when there is a keyring and it did not take them.
    package static let closedKeyringAdvice =
        "your keyring is locked or didn't take them; unlock it, and rv moves them there"

    /// The servers whose tokens are in `mcp-oauth/` as files, by name.
    package static func serversInFiles(configDirectory: URL) -> [String] {
        let directory = configDirectory.appendingPathComponent(directoryName, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            guard name.hasPrefix(".") == false, name.hasSuffix(".json"), name.count > ".json".count else { return nil }
            return String(name.dropLast(".json".count))
        }.sorted()
    }
}
