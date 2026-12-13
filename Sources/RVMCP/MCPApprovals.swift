#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore
import RVIsolation
import Synchronization

/// The tool definition an approval was asked for. A grant is consumed only
/// while the tool is still listed with this definition and pin status, so
/// a definition that changes after approval asks again.
public struct MCPToolBinding: Sendable, Equatable {
    /// Hash of the tool object as listed this session; empty when it was
    /// not listed.
    public var definitionHash: String
    public var pinStatus: MCPToolPinStatus

    public init(definitionHash: String, pinStatus: MCPToolPinStatus) {
        self.definitionHash = definitionHash
        self.pinStatus = pinStatus
    }

    /// No listing to bind to: callers outside the gateway, and tests.
    public static let unbound = MCPToolBinding(definitionHash: "", pinStatus: .pinned)
}

/// One `ask` tool call waiting for, or holding, a human decision. Bound to
/// the exact arguments so an approval cannot be reused for a different call.
public struct MCPApprovalRequest: Sendable, Equatable {
    public enum State: String, Sendable {
        case pending
        case granted
    }

    public var id: String
    public var server: String
    public var tool: String
    public var argumentsHash: String
    public var argumentKeys: [String]
    /// The definition the call was made against; part of every MAC.
    public var binding: MCPToolBinding
    public var requestedAt: Date
    public var state: State
    /// Written by `rv mcp approve`; a grant without a valid MAC is forged.
    public var grantMAC: String?
    /// MAC of the confirmation code, bound to this call. The plaintext code is
    /// printed once on the gateway stderr, not stored in this file.
    public var codeMAC: String?

    public init(
        id: String, server: String, tool: String, argumentsHash: String, argumentKeys: [String],
        binding: MCPToolBinding = .unbound,
        requestedAt: Date, state: State, grantMAC: String? = nil, codeMAC: String? = nil, argumentKeysMAC: String? = nil
    ) {
        self.id = id
        self.server = server
        self.tool = tool
        self.argumentsHash = argumentsHash
        self.argumentKeys = argumentKeys
        self.binding = binding
        self.requestedAt = requestedAt
        self.state = state
        self.grantMAC = grantMAC
        self.codeMAC = codeMAC
        self.argumentKeysMAC = argumentKeysMAC
    }

    /// Canonical argument-key list. One JSON array, so a same-uid edit of the
    /// names is a different MAC input than the hash alone.
    static func argumentKeyField(_ keys: [String]) -> String {
        JSONValue.array(keys.map(JSONValue.string)).compactText
    }

    /// MAC of the names shown for this call, without the one-time code.
    /// `codeMAC` binds the same names plus the code.
    public var argumentKeysMAC: String?

    var grantFields: [String] {
        MCPApprovalStore.boundFields(
            id: id, server: server, tool: tool, argumentsHash: argumentsHash, argumentKeys: argumentKeys,
            binding: binding)
    }
}

/// A recorded pending request.
public struct MCPApprovalTicket: Sendable, Equatable {
    public var id: String
    /// The plaintext confirmation code, when this process can show it: it
    /// minted the code just now, or it printed it for this same call
    /// before. Nil when no signing key exists, or when another process
    /// printed the code for a request that is still waiting (`reused`).
    public var code: String?
    /// The call was already waiting with a code. That code still
    /// approves it: a retry never changes the code the person is reading.
    public var reused: Bool

    public init(id: String, code: String? = nil, reused: Bool = false) {
        self.id = id
        self.code = code
        self.reused = reused
    }
}

/// Confirmation codes this gateway printed, held in this process's memory
/// only (never on disk), so a retry of the same call shows the same code
/// again. Keyed by the request's id and every field its code MAC binds, so
/// a different call, or a new request for the same call, never finds one.
public final class MCPShownCodes: Sendable {
    public static let capacity = MCPApprovalStore.maximumRequests

    private struct State {
        var codes: [[String]: String] = [:]
        var order: [[String]] = []
    }

    private let state = Mutex(State())

    public init() {}

    func remember(_ code: String, for key: [String]) {
        state.withLock { state in
            if state.codes.updateValue(code, forKey: key) == nil { state.order.append(key) }
            while state.order.count > Self.capacity {
                state.codes[state.order.removeFirst()] = nil
            }
        }
    }

    func code(for key: [String]) -> String? {
        state.withLock { $0.codes[key] }
    }

    /// Fills in the code a retry should show again, and remembers a fresh one.
    func show(_ ticket: MCPApprovalTicket, key: [String]) -> MCPApprovalTicket {
        if let code = ticket.code {
            remember(code, for: key)
            return ticket
        }
        guard ticket.reused, let code = code(for: key) else { return ticket }
        return MCPApprovalTicket(id: ticket.id, code: code, reused: true)
    }
}

public enum MCPGrantLookup: Sendable, Equatable {
    case none
    case granted(id: String)
    /// A `granted` entry whose MAC does not verify; it has been removed.
    case forged(id: String)
}

/// What the gateway core needs from approvals; tests pass in-memory closures.
public struct MCPApprovalGate: Sendable {
    /// A granted approval for exactly this call against this definition, consumed on use.
    public var consumeGrant: @Sendable (
        _ server: String, _ tool: String, _ argumentsHash: String, _ argumentKeys: [String], _ binding: MCPToolBinding
    ) -> MCPGrantLookup
    /// Records (or reuses) a pending request. Nil when it could not be stored.
    public var request: @Sendable (
        _ server: String, _ tool: String, _ argumentsHash: String, _ keys: [String], _ binding: MCPToolBinding
    ) -> MCPApprovalTicket?

    public init(
        consumeGrant: @escaping @Sendable (String, String, String, [String], MCPToolBinding) -> MCPGrantLookup,
        request: @escaping @Sendable (String, String, String, [String], MCPToolBinding) -> MCPApprovalTicket?
    ) {
        self.consumeGrant = consumeGrant
        self.request = request
    }

    /// `shown` holds the codes this gateway printed; one per serve process.
    public static func store(_ store: MCPApprovalStore, shown: MCPShownCodes = MCPShownCodes()) -> MCPApprovalGate {
        MCPApprovalGate(
            consumeGrant: { store.consumeGrant(server: $0, tool: $1, argumentsHash: $2, argumentKeys: $3, binding: $4) },
            request: { server, tool, hash, keys, binding in
                store.request(server: server, tool: tool, argumentsHash: hash, argumentKeys: keys, binding: binding)
                    .map { ticket in
                        shown.show(ticket, key: MCPApprovalStore.boundFields(
                            id: ticket.id, server: server, tool: tool, argumentsHash: hash, argumentKeys: keys,
                            binding: binding))
                    }
            })
    }
}

/// `~/.config/rv/mcp-approvals.json` (0600), shared by every `rv mcp serve`
/// and `rv mcp approve`; each change holds an exclusive lock on a sibling
/// lock file. Entries older than a day are dropped. Grants and confirmation
/// codes are MAC'd with the approvals key, so editing this file cannot
/// approve anything.
public struct MCPApprovalStore: Sendable {
    public static let fileName = "mcp-approvals.json"
    public static let lifetime: TimeInterval = 24 * 60 * 60
    public static let maximumRequests = 256

    public var configDirectory: URL
    public var signing: MCPApprovalSigning
    public var clock: @Sendable () -> Date

    public init(configDirectory: URL, signing: MCPApprovalSigning, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.configDirectory = configDirectory
        self.signing = signing
        self.clock = clock
    }

    var fileURL: URL { configDirectory.appendingPathComponent(Self.fileName) }

    public func pending() -> [MCPApprovalRequest] {
        withLockedRequests { requests in requests.filter { $0.state == .pending } } ?? []
    }

    /// One pending request, and one code, per call. A retry of the same
    /// call (same server, tool, arguments, argument names, and definition)
    /// gets the same request back with its code untouched, so the code the
    /// person is reading keeps working; the plaintext is not stored, so the
    /// ticket carries no code then (`reused`). A different call never
    /// matches. A request that never got a code (no key when it asked) gets
    /// one now: nobody can be reading an older one.
    public func request(
        server: String, tool: String, argumentsHash: String, argumentKeys: [String], binding: MCPToolBinding = .unbound
    ) -> MCPApprovalTicket? {
        guard signing.honorsGrants else { return nil }
        return withLockedRequests { requests in
            // The code exists only if its MAC could be made (this enrolls
            // the key on first use). A ticket is still recorded without
            // one, exactly as when no key could be loaded before.
            let codeCandidate = MCPConfirmationCode.generate()
            func codeMAC(_ id: String) -> String? {
                signing.mac(
                    .code, Self.codeFields(
                        id: id, server: server, tool: tool, argumentsHash: argumentsHash, argumentKeys: argumentKeys,
                        binding: binding, code: codeCandidate),
                    true)
            }
            func keysMAC(_ id: String) -> String? {
                signing.mac(
                    .argumentKeys, Self.boundFields(
                        id: id, server: server, tool: tool, argumentsHash: argumentsHash, argumentKeys: argumentKeys,
                        binding: binding),
                    true)
            }
            func liveCode(for mac: String?) -> String? {
                mac == nil ? nil : codeCandidate
            }
            if let index = requests.firstIndex(where: {
                $0.server == server && $0.tool == tool && $0.argumentsHash == argumentsHash
                    && $0.argumentKeys == argumentKeys && $0.binding == binding && $0.state == .pending
            }) {
                // Nothing is rewritten: the row, and the MACs the person's
                // code is checked against, stay exactly as they were.
                if requests[index].codeMAC != nil {
                    return MCPApprovalTicket(id: requests[index].id, code: nil, reused: true)
                }
                if requests[index].argumentKeysMAC == nil {
                    requests[index].argumentKeysMAC = keysMAC(requests[index].id)
                }
                let mac = codeMAC(requests[index].id)
                requests[index].codeMAC = mac
                return MCPApprovalTicket(id: requests[index].id, code: liveCode(for: mac))
            }
            let id = Self.newID()
            let mac = codeMAC(id)
            let code = liveCode(for: mac)
            let request = MCPApprovalRequest(
                id: id, server: server, tool: tool, argumentsHash: argumentsHash,
                argumentKeys: argumentKeys, binding: binding, requestedAt: clock(), state: .pending,
                codeMAC: mac, argumentKeysMAC: keysMAC(id))
            requests.append(request)
            while requests.count > Self.maximumRequests {
                guard let index = requests.firstIndex(where: { $0.state == .pending && $0.id != request.id }) else {
                    requests.removeAll { $0.id == request.id }
                    return nil
                }
                requests.remove(at: index)
            }
            return MCPApprovalTicket(id: id, code: code)
        } ?? nil
    }

    /// A grant signed for this call against this tool definition. A grant
    /// for another definition (the tool changed since) stays unused.
    public func consumeGrant(
        server: String, tool: String, argumentsHash: String, argumentKeys: [String], binding: MCPToolBinding = .unbound
    ) -> MCPGrantLookup {
        guard signing.honorsGrants else { return .none }
        return withLockedRequests { requests in
            guard let index = requests.firstIndex(where: {
                $0.server == server && $0.tool == tool && $0.argumentsHash == argumentsHash && $0.binding == binding
                    && $0.state == .granted
            }) else { return MCPGrantLookup.none }
            // The hash alone is not the call. A grant signed for other key names stays put.
            guard requests[index].argumentKeys == argumentKeys else { return MCPGrantLookup.none }
            // Verify the row as read under this lock. No key to verify
            // with (.noKey): leave the grant for a keyed gateway instead of
            // deleting a legitimate approval as "forged".
            switch signing.verify(requests[index].grantMAC, .grant, requests[index].grantFields) {
            case .noKey:
                return MCPGrantLookup.none
            case .forged:
                return .forged(id: requests.remove(at: index).id)
            case .valid:
                return .granted(id: requests.remove(at: index).id)
            }
        } ?? MCPGrantLookup.none
    }

    /// Whether the stored names are the names inside `argumentKeysMAC`.
    /// A missing MAC or a rewritten list is not something to show or sign.
    public func argumentKeysAreBound(_ request: MCPApprovalRequest) -> Bool {
        signing.verify(request.argumentKeysMAC, .argumentKeys, request.grantFields) == .valid
    }

    /// Whether `typed` is the code for this pending request as it stands now.
    /// Server, tool, argument hash, and argument key names are part of the MAC, so a rewrite fails.
    public func verifyCode(id: String, typed: String) -> Bool {
        guard signing.honorsGrants else { return false }
        let request = withLockedRequests { requests in requests.first { $0.id == id && $0.state == .pending } } ?? nil
        guard let request else { return false }
        // The row is read before the verify call, so the MAC judges the
        // row as it stands now, not one swapped in during a key load.
        return signing.verify(request.codeMAC, .code, Self.codeFields(
            id: request.id, server: request.server, tool: request.tool, argumentsHash: request.argumentsHash,
            argumentKeys: request.argumentKeys, binding: request.binding, code: typed)) == .valid
    }

    public func hasCode(id: String) -> Bool {
        (withLockedRequests { requests in requests.first { $0.id == id }?.codeMAC } ?? nil) != nil
    }

    /// Pending → granted, signed for this exact call. Nil when no pending
    /// request has this id, the row no longer matches, or no key can be made.
    /// The check and the write happen in one locked read of the file. A row
    /// that changed after the user was shown `server`/`tool`/`argumentsHash`
    /// or the argument key names is left pending and unsigned.
    public func grant(
        id: String, server: String, tool: String, argumentsHash: String, argumentKeys: [String],
        binding: MCPToolBinding = .unbound
    ) -> MCPApprovalRequest? {
        guard signing.honorsGrants else { return nil }
        return withLockedRequests { requests in
            guard let index = requests.firstIndex(where: { $0.id == id && $0.state == .pending }) else { return nil }
            guard requests[index].server == server, requests[index].tool == tool,
                requests[index].argumentsHash == argumentsHash, requests[index].argumentKeys == argumentKeys,
                requests[index].binding == binding
            else { return nil }
            guard signing.verify(requests[index].argumentKeysMAC, .argumentKeys, requests[index].grantFields) == .valid,
                let grantMAC = signing.mac(.grant, requests[index].grantFields, true)
            else { return nil }
            requests[index].state = .granted
            requests[index].grantMAC = grantMAC
            return requests[index]
        } ?? nil
    }

    static func boundFields(
        id: String, server: String, tool: String, argumentsHash: String, argumentKeys: [String],
        binding: MCPToolBinding
    ) -> [String] {
        [
            id, server, tool, argumentsHash, MCPApprovalRequest.argumentKeyField(argumentKeys),
            binding.definitionHash, binding.pinStatus.rawValue,
        ]
    }

    static func codeFields(
        id: String, server: String, tool: String, argumentsHash: String, argumentKeys: [String],
        binding: MCPToolBinding, code: String
    ) -> [String] {
        boundFields(
            id: id, server: server, tool: tool, argumentsHash: argumentsHash, argumentKeys: argumentKeys,
            binding: binding
        ) + [MCPConfirmationCode.normalize(code)]
    }

    /// Removes a request in any state.
    public func remove(id: String) -> MCPApprovalRequest? {
        withLockedRequests { requests in
            guard let index = requests.firstIndex(where: { $0.id == id }) else { return nil }
            return requests.remove(at: index)
        } ?? nil
    }

    static func newID() -> String {
        (0..<4).map { _ in UInt8.random(in: 0...255).paddedDigits(width: 2, radix: 16) }.joined()
    }

    /// Requests still inside their lifetime. `requestedAt` is not MAC'd, so
    /// a future date smuggled into the file must not keep a grant alive
    /// past its real lifetime.
    static func unexpired(_ requests: [MCPApprovalRequest], now: Date) -> [MCPApprovalRequest] {
        let cutoff = now.addingTimeInterval(-lifetime)
        return requests.filter { $0.requestedAt > cutoff && $0.requestedAt <= now.addingTimeInterval(300) }
    }

    /// The pending requests as the file holds them now, with the same
    /// expiry applied in memory. A look only: no lock, no directory, no
    /// write, so a glance never touches rv's config. Unreadable or unsafe
    /// reads as none. Never use it to decide a grant: `pending()` is the
    /// locked read.
    public func peekPending() -> [MCPApprovalRequest] {
        guard case .success(let data?) = OwnerOnlyFile.read(fileURL, maximumBytes: 4 * 1024 * 1024) else { return [] }
        return Self.unexpired(Self.decode(data), now: clock()).filter { $0.state == .pending }
    }

    private func withLockedRequests<T>(_ body: (inout [MCPApprovalRequest]) -> T) -> T? {
        do {
            try FileManager.default.createDirectory(
                at: configDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        let lockPath = configDirectory.appendingPathComponent(".mcp-approvals.lock").path
        // unsafe: open gets the lock path as a C string that lives for the call.
        let lock = unsafe open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { return nil }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { return nil }
        defer { _ = flock(lock, LOCK_UN) }

        let original: [MCPApprovalRequest]
        switch OwnerOnlyFile.read(fileURL, maximumBytes: 4 * 1024 * 1024) {
        case .success(let data?): original = Self.decode(data)
        case .success(nil): original = []
        case .failure: return nil
        }
        var requests = Self.unexpired(original, now: clock())
        let result = body(&requests)
        if requests != original {
            guard OwnerOnlyFile.write(Data(Self.encode(requests).prettyText.utf8), to: fileURL) else { return nil }
        }
        return result
    }

    static func encode(_ requests: [MCPApprovalRequest]) -> JSONValue {
        let formatter = ISO8601DateFormatter()
        return .object([
            "version": .int(1),
            "requests": .array(requests.map { request in
                var object = JSONObject()
                object["id"] = .string(request.id)
                object["server"] = .string(request.server)
                object["tool"] = .string(request.tool)
                object["argumentsHash"] = .string(request.argumentsHash)
                object["argumentKeys"] = .array(request.argumentKeys.map(JSONValue.string))
                object["definitionHash"] = .string(request.binding.definitionHash)
                object["pinStatus"] = .string(request.binding.pinStatus.rawValue)
                object["requestedAt"] = .string(formatter.string(from: request.requestedAt))
                object["state"] = .string(request.state.rawValue)
                if let mac = request.grantMAC { object["grantMAC"] = .string(mac) }
                if let mac = request.codeMAC { object["codeMAC"] = .string(mac) }
                if let mac = request.argumentKeysMAC { object["argumentKeysMAC"] = .string(mac) }
                return .object(object)
            }),
        ])
    }

    static func decode(_ data: Data) -> [MCPApprovalRequest] {
        let formatter = ISO8601DateFormatter()
        guard let root = try? JSONValue.parse(data), let items = root["requests"]?.arrayValue else { return [] }
        return items.compactMap { item in
            guard let id = item["id"]?.stringValue, let server = item["server"]?.stringValue,
                let tool = item["tool"]?.stringValue, let hash = item["argumentsHash"]?.stringValue,
                let requested = item["requestedAt"]?.stringValue.flatMap(formatter.date(from:)),
                let state = item["state"]?.stringValue.flatMap(MCPApprovalRequest.State.init(rawValue:))
            else { return nil }
            // A row without a readable binding decodes as unverified; its
            // MACs then do not verify, so it is never shown or granted.
            let binding = MCPToolBinding(
                definitionHash: item["definitionHash"]?.stringValue ?? "",
                pinStatus: item["pinStatus"]?.stringValue.flatMap(MCPToolPinStatus.init(rawValue:)) ?? .unverified)
            return MCPApprovalRequest(
                id: id, server: server, tool: tool, argumentsHash: hash,
                argumentKeys: item["argumentKeys"]?.stringArray ?? [], binding: binding, requestedAt: requested, state: state,
                grantMAC: item["grantMAC"]?.stringValue, codeMAC: item["codeMAC"]?.stringValue,
                argumentKeysMAC: item["argumentKeysMAC"]?.stringValue)
        }
    }
}

extension JSONValue {
    /// Object keys sorted at every level: equal values hash equally.
    public var canonicalText: String {
        switch self {
        case .array(let items):
            return "[" + items.map(\.canonicalText).joined(separator: ",") + "]"
        case .object(let object):
            let body = object.keys.sorted().compactMap { key in
                object[key].map { JSONValue.string(key).compactText + ":" + $0.canonicalText }
            }
            return "{" + body.joined(separator: ",") + "}"
        default:
            return compactText
        }
    }

    public var canonicalHash: String {
        RVDigest.sha256Hex(Array(canonicalText.utf8))
    }
}
