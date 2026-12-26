import Foundation
import Synchronization
import Testing
@testable import RVMCP
import RVSecrets

/// Where `rv mcp connect`'s tokens go on Linux: the keyring when it takes
/// them, a file when it does not, never lost in between.
@Suite struct MCPOAuthKeyringStoreTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-oauth-keyring-\(UUID().uuidString)")

    private func tokens(_ access: String) throws -> MCPOAuthTokens {
        MCPOAuthTokens(
            accessToken: access, refreshToken: "rt-\(access)",
            tokenEndpoint: try #require(URL(string: "https://auth.example/token")), clientID: "c",
            resource: "https://a.example/mcp")
    }

    private func store(_ keyring: FakeKeyring, personPresent: Bool = false) -> MCPOAuthTokenStore {
        MCPOAuthKeyringStore(
            configDirectory: directory, keyring: keyring.interface, personPresent: personPresent
        ).tokenStore
    }

    private var names: [String] {
        let folder = directory.appendingPathComponent(MCPOAuthTokenStore.directoryName).path
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasSuffix(".lock") == false }.sorted()
    }

    private func clean() { try? FileManager.default.removeItem(at: directory) }

    @Test func anOpenKeyringTakesTheTokensAndNoFileHoldsThem() throws {
        defer { clean() }
        let keyring = FakeKeyring()
        let store = store(keyring, personPresent: true)
        #expect(store.place("linear") == nil)
        #expect(store.save("linear", try tokens("one")))
        #expect(names == [".linear.keyring"])
        #expect(store.place("linear") == .keyring)
        #expect(store.load("linear") == (try tokens("one")))

        #expect(store.save("linear", try tokens("two")))
        #expect(store.load("linear") == (try tokens("two")))
        #expect(names == [".linear.keyring"])

        #expect(store.remove("linear"))
        #expect(keyring.items.isEmpty)
        #expect(names.isEmpty)
        #expect(store.load("linear") == nil)
    }

    @Test func withoutAKeyringTheyStayInAnOwnerOnlyFileThatSaysWhy() throws {
        defer { clean() }
        let store = store(FakeKeyring(.unreachable), personPresent: true)
        #expect(store.save("linear", try tokens("one")))
        #expect(names == ["linear.json"])
        let path = MCPOAuthTokenStore.fileURL("linear", configDirectory: directory).path
        #expect(store.place("linear") == .file(path: path, advice: "no keyring here"))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(store.load("linear") == (try tokens("one")))
        #expect(MCPOAuthTokenStore.serversInFiles(configDirectory: directory) == ["linear"])
        // Nothing was ever in a keyring, so none has to answer.
        #expect(store.remove("linear"))
        #expect(names.isEmpty)
    }

    @Test func aFileFromAnOlderRvMovesWhenItIsNextRead() throws {
        defer { clean() }
        #expect(MCPOAuthTokenStore.file(configDirectory: directory).save("linear", try tokens("one")))
        let keyring = FakeKeyring()
        #expect(store(keyring).load("linear") == (try tokens("one")))
        #expect(names == [".linear.keyring"])
        #expect(keyring.items["linear"] == (try tokens("one")).encoded())
    }

    /// `rv mcp serve` has nobody to answer a password prompt.
    @Test func aLockedKeyringIsNotAskedWithNobodyThere() throws {
        defer { clean() }
        #expect(MCPOAuthTokenStore.file(configDirectory: directory).save("linear", try tokens("one")))
        let keyring = FakeKeyring(.asks)
        let serve = store(keyring)
        #expect(serve.load("linear") == (try tokens("one")))
        #expect(serve.save("linear", try tokens("two")))
        #expect(keyring.calls.isEmpty)
        #expect(names == ["linear.json"])
        #expect(serve.load("linear") == (try tokens("two")))

        // Someone at `rv mcp connect` can unlock it.
        #expect(store(keyring, personPresent: true).save("linear", try tokens("three")))
        #expect(names == [".linear.keyring"])
        #expect(keyring.items["linear"] == (try tokens("three")).encoded())
    }

    /// Deleting the file is the last step: a keyring that loses, cuts or
    /// refuses the tokens leaves them where they were.
    @Test(arguments: [FakeKeyring.Mode.refuses, .forgets, .garbles])
    func theFileGoesOnlyOnceTheKeyringGivesTheSameTokensBack(_ mode: FakeKeyring.Mode) throws {
        defer { clean() }
        #expect(MCPOAuthTokenStore.file(configDirectory: directory).save("linear", try tokens("one")))
        let store = store(FakeKeyring(mode))
        #expect(store.load("linear") == (try tokens("one")))
        #expect(names.contains("linear.json"))
        #expect(store.save("linear", try tokens("two")))
        #expect(store.load("linear") == (try tokens("two")))
        // The keyring says it holds nothing, so nothing says that it does.
        #expect(names == ["linear.json"])
        #expect(store.remove("linear"))
    }

    /// The keyring took tokens before and is out of reach for the next ones.
    @Test func aFileIsNewerThanWhatTheKeyringHolds() throws {
        defer { clean() }
        let keyring = FakeKeyring()
        let store = store(keyring)
        #expect(store.save("linear", try tokens("one")))
        keyring.mode = .unreachable
        #expect(store.save("linear", try tokens("two")))
        #expect(names == [".linear.keyring", "linear.json"])
        #expect(store.load("linear") == (try tokens("two")))
        keyring.mode = .open
        #expect(store.load("linear") == (try tokens("two")))
        #expect(names == [".linear.keyring"])
        #expect(keyring.items["linear"] == (try tokens("two")).encoded())
    }

    @Test func forgettingFailsWhileTheKeyringMayStillHoldThem() throws {
        defer { clean() }
        let keyring = FakeKeyring()
        let store = store(keyring)
        #expect(store.save("linear", try tokens("one")))
        keyring.mode = .unreachable
        #expect(store.remove("linear") == false)
        #expect(store.place("linear") == .keyring)
        keyring.mode = .open
        #expect(store.remove("linear"))
        #expect(names.isEmpty)
    }

    /// Asking a keyring starts one, so a server nobody signed in to is not
    /// looked up in it.
    @Test func aServerWithoutASignInAsksNoKeyring() {
        defer { clean() }
        let keyring = FakeKeyring()
        let store = store(keyring)
        #expect(store.load("linear") == nil)
        #expect(store.remove("linear"))
        #expect(keyring.calls.isEmpty)
    }

    /// A refresh reads the store while it holds the server's lock.
    @Test func aReadUnderTheLockNeitherWaitsNorMovesTheFile() throws {
        defer { clean() }
        #expect(MCPOAuthTokenStore.file(configDirectory: directory).save("linear", try tokens("one")))
        let keyring = FakeKeyring()
        let store = store(keyring)
        let read = Mutex<MCPOAuthTokens?>(nil)
        let started = ContinuousClock.now
        #expect(store.withExclusiveLock("linear") { read.withLock { $0 = store.load("linear") } })
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(read.withLock { $0 } == (try tokens("one")))
        #expect(keyring.calls.isEmpty)
        #expect(names == ["linear.json"])
    }

    @Test func serveSaysWhenASignInCannotBeReadFromTheKeyring() throws {
        defer { clean() }
        let keyring = FakeKeyring()
        let lines = Mutex<[String]>([])
        let store = store(keyring).reporting { line in lines.withLock { $0.append(line) } }
        #expect(store.save("linear", try tokens("one")))
        #expect(store.load("linear") != nil)
        #expect(store.load("github") == nil)
        #expect(lines.withLock { $0 }.isEmpty)
        keyring.mode = .unreachable
        #expect(store.load("linear") == nil)
        let said = lines.withLock { $0 }
        #expect(said.count == 1)
        #expect(said.first?.contains("MCP server linear: its sign-in is in the desktop keyring") == true)
    }

    @Test func adviceFitsWhatIsMissing() {
        #expect(MCPOAuthTokenStore.keyringAdvice(.available(tool: "/usr/bin/secret-tool", environment: [:])) == nil)
        #expect(MCPOAuthTokenStore.keyringAdvice(.missingTool)?.contains("libsecret-tools") == true)
        #expect(MCPOAuthTokenStore.keyringAdvice(.noSessionBus)?.contains("no desktop session") == true)
    }
}

/// A keyring in memory that can misbehave in the ways a real one does.
final class FakeKeyring: Sendable {
    enum Mode: Sendable {
        case open
        /// Works, after a password prompt.
        case asks
        case unreachable
        case refuses
        /// Says it stored a value and did not.
        case forgets
        /// Gives back something else than it was given.
        case garbles
    }

    private struct State {
        var mode: Mode
        var items: [String: Data] = [:]
        var calls: [String] = []
    }

    private let state: Mutex<State>

    init(_ mode: Mode = .open) { state = Mutex(State(mode: mode)) }

    var mode: Mode {
        get { state.withLock { $0.mode } }
        set { state.withLock { $0.mode = newValue } }
    }
    var items: [String: Data] { state.withLock { $0.items } }
    var calls: [String] { state.withLock { $0.calls } }

    var interface: MCPOAuthKeyring {
        MCPOAuthKeyring(
            unreachable: { self.mode == .unreachable ? "no keyring here" : nil },
            isOpen: { self.mode != .asks && self.mode != .unreachable },
            read: { server in
                self.state.withLock { state in
                    state.calls.append("read \(server)")
                    guard state.mode != .unreachable, let data = state.items[server] else { return nil }
                    return state.mode == .garbles ? data.dropLast() : data
                }
            },
            write: { server, data in
                self.state.withLock { state in
                    state.calls.append("write \(server)")
                    switch state.mode {
                    case .open, .asks, .garbles: state.items[server] = data
                    case .forgets: break
                    case .refuses, .unreachable: return false
                    }
                    return true
                }
            },
            delete: { server in
                self.state.withLock { state in
                    state.calls.append("delete \(server)")
                    guard state.mode != .unreachable else { return false }
                    state.items[server] = nil
                    return true
                }
            })
    }
}
