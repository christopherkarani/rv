import Foundation
import RVIPC
import RVService
import RVXPC

public struct HelloAckView: Sendable, Equatable {
    public var protocolName: String
    public var serviceSemver: String
    public var status: HandshakeStatus

    public init(protocolName: String, serviceSemver: String, status: HandshakeStatus) {
        self.protocolName = protocolName
        self.serviceSemver = serviceSemver
        self.status = status
    }

    public init(_ ack: HelloAck) {
        self.init(
            protocolName: ack.protocolName,
            serviceSemver: ack.serviceSemver,
            status: ack.status
        )
    }
}

public enum ServiceTransportError: Error, Sendable, Equatable {
    /// rvd is positively absent: the connect failed before any request byte
    /// was sent (Linux: ENOENT/ECONNREFUSED on the uid-derived socket). The
    /// hook's owner observe mode steps aside only for this; throw
    /// `.interrupted` for any connection that may have reached rvd.
    case connectFailed
    case timeout
    case interrupted
    case decodeFailed
    case unexpected
}

public protocol ServiceTransport: Sendable {
    /// One-shot evaluate budget: connect (200) + request (500) = 700 ms.
    var oneShotEvaluateTimeoutMs: Int { get }
    func hello(clientSemver: String) async throws -> HelloAckView
    func send(_ body: Data) async throws -> Data
    func send(_ body: Data, timeoutMs: Int) async throws -> Data
    /// Hook-consult send: daemon identity may use the sibling pin when no
    /// trust manifest is installed (see `XPCEvaluateClient.DaemonTrustMode`).
    func sendHookConsult(_ body: Data, timeoutMs: Int) async throws -> Data
    /// Hello over the hook-consult session: proves the daemon the way hooks
    /// do, so a healthy manifest-free install reads as reachable.
    func helloHookConsult(clientSemver: String) async throws -> HelloAckView
    /// Drops the current transport connection after a failed or skewed handshake.
    func invalidate()
    /// A transport for `events` long polls: its own connection where the
    /// transport has one, so a poll parked in rvd never holds the lock or
    /// the connection other requests use. Default: this transport.
    func longPollChannel() -> any ServiceTransport
}

extension ServiceTransport {
    public var oneShotEvaluateTimeoutMs: Int { 700 }

    public func longPollChannel() -> any ServiceTransport { self }

    public func send(_ body: Data, timeoutMs: Int) async throws -> Data {
        _ = timeoutMs
        return try await send(body)
    }

    public func sendHookConsult(_ body: Data, timeoutMs: Int) async throws -> Data {
        try await send(body, timeoutMs: timeoutMs)
    }

    public func helloHookConsult(clientSemver: String) async throws -> HelloAckView {
        try await hello(clientSemver: clientSemver)
    }
}

#if canImport(XPC)
public struct XPCServiceTransport: ServiceTransport {
    public static let serviceName = RVService.machServiceName
    public var connectTimeoutMs: Int
    public var requestTimeoutMs: Int
    private let session: XPCEvaluateClient
    private let hookSession: XPCEvaluateClient

    /// `hookSiblingDaemonPath` pins the hook-consult session to a specific
    /// `rvd` (doctor/status pass `~/.local/bin/rvd`, the binary hooks pin);
    /// nil pins the `rvd` beside the running executable.
    public init(
        connectTimeoutMs: Int = 200,
        requestTimeoutMs: Int = 500,
        hookSiblingDaemonPath: String? = nil
    ) {
        self.connectTimeoutMs = connectTimeoutMs
        self.requestTimeoutMs = requestTimeoutMs
        self.session = XPCEvaluateClient(serviceName: Self.serviceName)
        self.hookSession = XPCEvaluateClient(
            serviceName: Self.serviceName,
            daemonTrust: .hookConsult,
            siblingDaemonPath: hookSiblingDaemonPath
        )
    }

    public func hello(clientSemver: String) async throws -> HelloAckView {
        let hello = Hello(protocolName: ProtocolVersion.name, clientSemver: clientSemver)
        let body = try IPCJSON.encode(hello)
        let reply = try await perform(body, timeoutMs: connectTimeoutMs)
        do {
            return HelloAckView(try IPCJSON.decode(HelloAck.self, from: reply))
        } catch {
            session.invalidate()
            throw ServiceTransportError.decodeFailed
        }
    }

    public func helloHookConsult(clientSemver: String) async throws -> HelloAckView {
        let hello = Hello(protocolName: ProtocolVersion.name, clientSemver: clientSemver)
        let body = try IPCJSON.encode(hello)
        let reply = try await perform(body, timeoutMs: connectTimeoutMs, on: hookSession)
        do {
            return HelloAckView(try IPCJSON.decode(HelloAck.self, from: reply))
        } catch {
            hookSession.invalidate()
            throw ServiceTransportError.decodeFailed
        }
    }

    public var oneShotEvaluateTimeoutMs: Int {
        connectTimeoutMs + requestTimeoutMs
    }

    public func send(_ body: Data) async throws -> Data {
        try await perform(body, timeoutMs: requestTimeoutMs)
    }

    public func send(_ body: Data, timeoutMs: Int) async throws -> Data {
        try await perform(body, timeoutMs: timeoutMs)
    }

    public func sendHookConsult(_ body: Data, timeoutMs: Int) async throws -> Data {
        try await perform(body, timeoutMs: timeoutMs, on: hookSession)
    }

    /// Drops the current XPC connection.
    public func invalidate() {
        session.invalidate()
        hookSession.invalidate()
    }

    #if DEBUG
    /// `HOME` names another folder than this account's home directory.
    static func homeIsNotTheAccountHome() -> Bool {
        guard let home = ProcessInfo.processInfo.environment["HOME"], home.isEmpty == false,
            let directory = FileManager.default.homeDirectory(forUser: NSUserName())
        else { return false }
        let account = directory.resolvingSymlinksInPath().path
        return URL(fileURLWithPath: home).resolvingSymlinksInPath().path != account
    }
    #endif

    /// A transport with XPC sessions of its own.
    public func longPollChannel() -> any ServiceTransport {
        XPCServiceTransport(connectTimeoutMs: connectTimeoutMs, requestTimeoutMs: requestTimeoutMs)
    }

    var openedConnectionCount: Int { session.openedConnectionCount }

    private func perform(_ body: Data, timeoutMs: Int) async throws -> Data {
        try await perform(body, timeoutMs: timeoutMs, on: session)
    }

    private func perform(_ body: Data, timeoutMs: Int, on client: XPCEvaluateClient) async throws -> Data {
        #if DEBUG
        // A debug build run under a scratch HOME (the test suites), or with a
        // scratch home handed in through `CLIProcess`, never reaches the
        // owner's running rvd: it would judge and log the test's commands in
        // the owner's real log. It reads as rvd being down.
        if CLIProcess.context?.home != nil || Self.homeIsNotTheAccountHome() {
            throw ServiceTransportError.connectFailed
        }
        #endif
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await client.perform(body)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                throw ServiceTransportError.timeout
            }
            do {
                guard let first = try await group.next() else {
                    throw ServiceTransportError.unexpected
                }
                group.cancelAll()
                return first
            } catch {
                client.invalidate()
                group.cancelAll()
                throw error
            }
        }
    }
}
#endif
