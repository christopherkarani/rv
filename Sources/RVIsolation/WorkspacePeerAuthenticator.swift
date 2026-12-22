#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A component identity does not confer human or Agent Principal authority.
public enum TrustedRVComponentRole: String, Sendable, Codable, CaseIterable, Hashable {
    case cli, service, workspaceHost
    /// Trusted native operator UI. Establishes that this is genuine RV operator
    /// UI code — never that the human authorized anything. Least privilege:
    /// review ceremonies only; no execution, policy, approval, or secret access.
    case operatorUI
    /// The MCP approvals custodian (`rv-mcp-custodian` in RVApprovals.app).
    /// It alone may hold the approvals keychain item; the role proves code
    /// identity to its clients, never human authorization.
    case mcpCustodian
    /// The Laya judge pool supervisor (`rv-judge serve`, `dev.rv.judge`).
    /// Proves code identity to rvd before rvd trusts a verdict from it;
    /// confers nothing else.
    case judge
}

public struct PeerCodeIdentity: Sendable, Equatable {
    public let identifier: String
    public let teamIdentifier: String?
    public let cdHash: Data
    public let executablePath: String
    public let isAdHoc: Bool
    public let hardenedRuntime: Bool
    public let injectionExceptions: Set<String>
}

/// Non-wire evidence. Only platform authenticators construct it.
public struct PlatformPeerEvidence: Sendable, Equatable {
    public let processID: Int32
    public let effectiveUserID: UInt32
    public let auditToken: Data?
    public let codeIdentity: PeerCodeIdentity
    public let componentRole: TrustedRVComponentRole?

    init(processID: Int32, effectiveUserID: UInt32, auditToken: Data?,
         codeIdentity: PeerCodeIdentity, componentRole: TrustedRVComponentRole?) {
        self.processID = processID
        self.effectiveUserID = effectiveUserID
        self.auditToken = auditToken
        self.codeIdentity = codeIdentity
        self.componentRole = componentRole
    }
}

public enum PeerAuthenticationError: Error, Sendable, Equatable {
    case missingPeerEvidence
    case inconsistentPeerEvidence
    case codeLookup(Int32)
    case invalidCode(Int32)
    case invalidTrustConfiguration
}

extension PeerCodeIdentity {
    /// Placeholder for socket peers (Linux SO_PEERCRED). Kernel-attested
    /// pid/uid, but no code identity: `false` means "not verified", not
    /// "verified absent". Socket peers are never role-bearing.
    public static let unattributedSocket = PeerCodeIdentity(
        identifier: "unattributed-socket-peer",
        teamIdentifier: nil,
        cdHash: Data(),
        executablePath: "",
        isAdHoc: false,
        hardenedRuntime: false,
        injectionExceptions: []
    )
}

extension PlatformPeerEvidence {
    /// Role-less evidence for a kernel-attested same-user socket peer.
    /// Satisfies `hookConsult` (which needs a peer, not a role); every
    /// role-gated method keeps failing closed for socket peers.
    public static func socketPeer(processID: Int32, effectiveUserID: UInt32) -> PlatformPeerEvidence {
        PlatformPeerEvidence(
            processID: processID,
            effectiveUserID: effectiveUserID,
            auditToken: nil,
            codeIdentity: .unattributedSocket,
            componentRole: nil
        )
    }
}

#if os(macOS)
import Darwin
import Security
import enum RVDomain.PathText

/// No environment variable or user-owned file can add a component role.
/// An administrator installs this manifest and its artifacts under protected paths.
public struct ProtectedPeerTrustConfiguration: Sendable {
    struct Entry: Sendable {
        var role: TrustedRVComponentRole
        var requirement: String
        var requiredIdentifier: String?
        var requiredTeamIdentifier: String?
        var developmentCDHash: String?
        var developmentExecutablePath: String?
    }

    /// Wire shape before role resolution. `role` stays a string so an entry
    /// written by a newer RV (a role this build does not know) is skipped
    /// instead of invalidating the whole manifest. Known roles are then
    /// validated exactly as before. Mirrors `Sources/rv-c/daemon_trust.c`.
    private struct WireEntry: Decodable {
        var role: String
        var requirement: String?
        var requiredIdentifier: String?
        var requiredTeamIdentifier: String?
        var developmentCDHash: String?
        var developmentExecutablePath: String?
    }
    let entries: [Entry]
    public static let denyAll = ProtectedPeerTrustConfiguration(entries: [])
    public static let installedURL = URL(fileURLWithPath: "/Library/Application Support/RV/peer-trust.json")

    public static func installed() throws -> Self { try load(from: installedURL) }

    /// How a hook-consult client may authenticate its daemon. An installed
    /// manifest always wins. No manifest (one-click install) falls back to
    /// pinning the daemon to the sibling `rvd` bytes, mirroring the C front
    /// door's existing sibling-`rv-cli` exec trust. A manifest that exists
    /// but fails validation is tamper evidence: fail closed, never fall back.
    public enum HookTrustSource: Sendable {
        case manifest(ProtectedPeerTrustConfiguration)
        case siblingPin
        case invalid
    }

    public static func hookTrustSource() -> HookTrustSource {
        hookTrustSource(manifestPath: installedURL.path)
    }

    static func hookTrustSource(manifestPath: String) -> HookTrustSource {
        var info = stat()
        if lstat(manifestPath, &info) != 0 {
            return errno == ENOENT ? .siblingPin : .invalid
        }
        do {
            return .manifest(try load(from: URL(fileURLWithPath: manifestPath)))
        } catch {
            return .invalid
        }
    }

    init(entries: [Entry]) { self.entries = entries }

    /// The hook-local evaluator's signing identifier (`RV_EVALUATOR_IDENTIFIER`).
    public static let hookEvaluatorIdentifier = "dev.rv.rv-hook-local"

    /// Whether the live `code` is the hook-local evaluator under this manifest.
    public func isHookEvaluator(code: SecCode, identity: PeerCodeIdentity) -> Bool {
        isHookEvaluator(identity: identity) { SecCodeCheckValidity(code, [], $0) == errSecSuccess }
    }

    /// The evaluator is not a manifest role: like the C hook
    /// (`has_evaluator_identity`, daemon_trust.c), it is derived from the
    /// production `service` entry. It is the hardened, uninjected,
    /// team-signed `dev.rv.rv-hook-local` from the team rvd is pinned to.
    /// A development (CDHash-pinned) service entry has no team to derive it
    /// from, so it gets no evaluator.
    func isHookEvaluator(identity: PeerCodeIdentity, satisfies: (SecRequirement) -> Bool) -> Bool {
        guard let service = entries.first(where: { $0.role == .service }),
              service.developmentCDHash == nil, let team = service.requiredTeamIdentifier,
              identity.hardenedRuntime, identity.injectionExceptions.isEmpty, !identity.isAdHoc,
              identity.identifier == Self.hookEvaluatorIdentifier, identity.teamIdentifier == team else { return false }
        let expression = "anchor apple generic and identifier \"\(Self.hookEvaluatorIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return satisfies(requirement)
    }

    /// Only `role`'s entry, as C `has_service_role` evaluates the daemon.
    func restricted(to role: TrustedRVComponentRole) -> Self {
        Self(entries: entries.filter { $0.role == role })
    }

    /// Roles this configuration can grant, in manifest order.
    var configuredRoles: [TrustedRVComponentRole] { entries.map(\.role) }

    public static func load(from url: URL) throws -> Self {
        guard protectedPath(url.path, file: true) else {
            throw PeerAuthenticationError.invalidTrustConfiguration
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PeerAuthenticationError.invalidTrustConfiguration }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, safe(info), hasNoAllowACL(fd: fd),
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= 65_536 else {
            throw PeerAuthenticationError.invalidTrustConfiguration
        }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw PeerAuthenticationError.invalidTrustConfiguration }
            if n == 0 { break }
            bytes.append(contentsOf: buffer.prefix(n))
            guard bytes.count <= 65_536 else { throw PeerAuthenticationError.invalidTrustConfiguration }
        }
        return try parse(bytes)
    }

    /// Manifest bytes → validated configuration. File ownership, mode and
    /// ACL checks belong to `load(from:)`; this is the content contract.
    static func parse(_ bytes: Data) throws -> Self {
        guard let wire = try? JSONDecoder().decode([WireEntry].self, from: bytes) else {
            throw PeerAuthenticationError.invalidTrustConfiguration
        }
        var entries: [Entry] = []
        for item in wire {
            guard let role = TrustedRVComponentRole(rawValue: item.role) else { continue }
            guard let requirement = item.requirement else {
                throw PeerAuthenticationError.invalidTrustConfiguration
            }
            entries.append(Entry(
                role: role,
                requirement: requirement,
                requiredIdentifier: item.requiredIdentifier,
                requiredTeamIdentifier: item.requiredTeamIdentifier,
                developmentCDHash: item.developmentCDHash,
                developmentExecutablePath: item.developmentExecutablePath
            ))
        }
        guard Set(entries.map(\.role)).count == entries.count else {
            throw PeerAuthenticationError.invalidTrustConfiguration
        }
        for entry in entries {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(entry.requirement as CFString, [], &requirement) == errSecSuccess,
                  requirement != nil else { throw PeerAuthenticationError.invalidTrustConfiguration }
            if let hash = entry.developmentCDHash {
                guard hash.count == 40, hash.allSatisfy({ $0.isHexDigit }),
                      let path = entry.developmentExecutablePath,
                      protectedPath(path, file: true),
                      entry.requirement == "cdhash H\"\(hash.lowercased())\"" else {
                    throw PeerAuthenticationError.invalidTrustConfiguration
                }
            } else {
                guard entry.developmentExecutablePath == nil,
                      let identifier = entry.requiredIdentifier,
                      let team = entry.requiredTeamIdentifier,
                      !identifier.isEmpty, !team.isEmpty,
                      identifier.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }),
                      team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                    throw PeerAuthenticationError.invalidTrustConfiguration
                }
            }
        }
        return Self(entries: entries)
    }

    func role(code: SecCode, identity: PeerCodeIdentity) -> TrustedRVComponentRole? {
        role(identity: identity) { SecCodeCheckValidity(code, [], $0) == errSecSuccess }
    }

    /// The role rule, with requirement validation injected: live peers check
    /// their dynamic code; `evaluateDaemon(atPath:)` checks on-disk bytes.
    func role(
        identity: PeerCodeIdentity, satisfies: (SecRequirement) -> Bool
    ) -> TrustedRVComponentRole? {
        // Protected bytes and a matching signature do not stop same-user
        // DYLD/debugger injection into an unhardened process. Such a process
        // remains factual code evidence but receives no component authority.
        guard identity.hardenedRuntime, identity.injectionExceptions.isEmpty else { return nil }
        for entry in entries {
            if let hash = entry.developmentCDHash {
                guard identity.cdHash.map({ String(format: "%02x", $0) }).joined() == hash.lowercased(),
                      identity.executablePath == entry.developmentExecutablePath,
                      Self.protectedPath(identity.executablePath, file: true) else { continue }
            } else {
                // Production identity must have a live non-ad-hoc team signature.
                guard !identity.isAdHoc,
                      identity.identifier == entry.requiredIdentifier,
                      identity.teamIdentifier == entry.requiredTeamIdentifier,
                      let teamIdentifier = identity.teamIdentifier else { continue }
                var productionRequirement: SecRequirement?
                let expression = "anchor apple generic and identifier \"\(identity.identifier)\" and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
                guard SecRequirementCreateWithString(expression as CFString, [], &productionRequirement) == errSecSuccess,
                      let productionRequirement,
                      satisfies(productionRequirement) else { continue }
            }
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(entry.requirement as CFString, [], &requirement) == errSecSuccess,
                  let requirement,
                  satisfies(requirement) else { continue }
            return entry.role
        }
        return nil
    }

    private static func safe(_ info: stat) -> Bool {
        info.st_uid == 0 && (info.st_mode & 0o022) == 0
    }

    // POSIX mode bits do not describe ACL authority. Conservatively reject every
    // allow entry (including read-only ones); platform deny-only ACLs are safe.
    static func hasNoAllowACL(path: String) -> Bool {
        // Existence first: a missing path and an ACL-less file both surface
        // as NULL/ENOENT, but only the latter carries no allow entries.
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        errno = 0
        guard let acl = acl_get_file(path, ACL_TYPE_EXTENDED) else {
            return errno == ENOENT
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        return hasNoAllowACL(acl)
    }

    static func hasNoAllowACL(fd: Int32) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return false }
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            return errno == ENOENT
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        return hasNoAllowACL(acl)
    }

    private static func hasNoAllowACL(_ acl: acl_t) -> Bool {
        guard acl_valid(acl) == 0 else { return false }
        var entry: acl_entry_t?
        var selector = Int32(ACL_FIRST_ENTRY.rawValue)
        while true {
            errno = 0
            let result = acl_get_entry(acl, selector, &entry)
            if result != 0 {
                // Darwin documents EINVAL at end-of-list. The ACL has already
                // been validated and selectors are exclusively FIRST/NEXT.
                return errno == EINVAL
            }
            guard let entry else { return false }
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0, tag == ACL_EXTENDED_DENY else { return false }
            selector = Int32(ACL_NEXT_ENTRY.rawValue)
        }
    }

    private static func protectedPath(_ path: String, file: Bool) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0"),
              URL(fileURLWithPath: path).standardizedFileURL.path == path else { return false }
        var current = path
        var first = true
        while true {
            var info = stat()
            guard lstat(current, &info) == 0, safe(info), hasNoAllowACL(path: current),
                  (info.st_mode & S_IFMT) == (first && file ? S_IFREG : S_IFDIR) else { return false }
            if current == "/" { return true }
            current = PathText.deletingLastComponent(current)
            first = false
        }
    }
}

public enum WorkspacePeerAuthenticator {
    /// Connection credentials identify the connector, not writers of forwarded FDs.
    public static func capture(
        fd: Int32, trust: ProtectedPeerTrustConfiguration = .denyAll
    ) throws -> PlatformPeerEvidence {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var pid: pid_t = 0
        var pidLength = socklen_t(MemoryLayout<pid_t>.size)
        var token = audit_token_t()
        var tokenLength = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLength) == 0,
              pidLength == MemoryLayout<pid_t>.size, pid > 0,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLength) == 0,
              tokenLength == MemoryLayout<audit_token_t>.size else {
            throw PeerAuthenticationError.missingPeerEvidence
        }
        let words = withUnsafeBytes(of: token) { Array($0.bindMemory(to: UInt32.self)) }
        guard words.count == 8, words[1] == uid, words[5] == UInt32(pid), words[7] != 0 else {
            throw PeerAuthenticationError.inconsistentPeerEvidence
        }
        let tokenBytes = withUnsafeBytes(of: token) { Data($0) }
        var code: SecCode?
        let result = SecCodeCopyGuestWithAttributes(nil,
            [kSecGuestAttributeAudit: tokenBytes] as CFDictionary, [], &code)
        guard result == errSecSuccess, let code else { throw PeerAuthenticationError.codeLookup(result) }
        return try MacOSPeerCodeVerifier.capture(code: code, processID: pid,
            effectiveUserID: uid, auditToken: tokenBytes, trust: trust)
    }
}

/// Consumes a dynamic code object derived at a trusted transport boundary.
public enum MacOSPeerCodeVerifier {
    /// Signing identity of the file at `path` (no dynamic-code binding).
    public static func staticIdentity(ofPath path: String) throws -> PeerCodeIdentity {
        var staticCode: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode)
        guard created == errSecSuccess, let staticCode else {
            throw PeerAuthenticationError.codeLookup(created)
        }
        let valid = SecStaticCodeCheckValidity(staticCode, [], nil)
        guard valid == errSecSuccess else { throw PeerAuthenticationError.invalidCode(valid) }
        return try identity(fromStaticCode: staticCode).identity
    }

    /// Sibling-pin check for one-click installs without a trust manifest:
    /// the live peer must be the exact on-disk sibling bytes (same canonical
    /// executable path, same CDHash). Any lookup failure is a mismatch.
    public static func matchesSibling(peer: PeerCodeIdentity, siblingPath: String) -> Bool {
        matches(peer: peer, path: siblingPath)
    }

    /// Path-pin check: the live peer must be the exact on-disk bytes at
    /// `path` (same canonical executable path, same CDHash). Used for the
    /// sibling `rvd` and for the bundled approvals custodian alike.
    public static func matches(peer: PeerCodeIdentity, path: String) -> Bool {
        guard !peer.cdHash.isEmpty,
              let peerPath = posixRealpath(peer.executablePath),
              let expectedPath = posixRealpath(path),
              peerPath == expectedPath,
              let onDisk = try? staticIdentity(ofPath: path) else { return false }
        return peer.cdHash == onDisk.cdHash
    }

    public static func capture(
        code: SecCode, processID: Int32, effectiveUserID: UInt32, auditToken: Data? = nil,
        trust: ProtectedPeerTrustConfiguration = .denyAll
    ) throws -> PlatformPeerEvidence {
        let valid = SecCodeCheckValidity(code, [], nil)
        guard valid == errSecSuccess else { throw PeerAuthenticationError.invalidCode(valid) }
        var staticCode: SecStaticCode?
        let staticResult = SecCodeCopyStaticCode(code, [], &staticCode)
        guard staticResult == errSecSuccess, let staticCode else {
            throw PeerAuthenticationError.codeLookup(staticResult)
        }
        let (identity, hash) = try identity(fromStaticCode: staticCode)
        // SecCodeCopyStaticCode's filesystem link alone is not security proof.
        // Rebind copied signing metadata to the original live code's exact hash.
        let hashText = hash.map { String(format: "%02x", $0) }.joined()
        var hashRequirement: SecRequirement?
        let parsed = SecRequirementCreateWithString("cdhash H\"\(hashText)\"" as CFString, [], &hashRequirement)
        guard parsed == errSecSuccess, let hashRequirement else {
            throw PeerAuthenticationError.invalidCode(parsed)
        }
        let bound = SecCodeCheckValidity(code, [], hashRequirement)
        guard bound == errSecSuccess else { throw PeerAuthenticationError.invalidCode(bound) }
        return PlatformPeerEvidence(processID: processID, effectiveUserID: effectiveUserID,
            auditToken: auditToken, codeIdentity: identity, componentRole: trust.role(code: code, identity: identity))
    }

    static func identity(fromStaticCode staticCode: SecStaticCode) throws -> (identity: PeerCodeIdentity, hash: Data) {
        var raw: CFDictionary?
        let result = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &raw)
        guard result == errSecSuccess, let info = raw as? [String: Any],
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              let hash = info[kSecCodeInfoUnique as String] as? Data,
              let executable = info[kSecCodeInfoMainExecutable as String] as? URL,
              let flags = info[kSecCodeInfoFlags as String] as? NSNumber else {
            throw PeerAuthenticationError.codeLookup(result)
        }
        let injectionKeys = [
            "com.apple.security.cs.allow-dyld-environment-variables",
            "com.apple.security.cs.disable-library-validation",
            "com.apple.security.get-task-allow",
            "get-task-allow",
            "com.apple.security.cs.allow-unsigned-executable-memory",
            "com.apple.security.cs.disable-executable-page-protection",
        ]
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        let injectionExceptions = Set(injectionKeys.filter { key in
            guard let value = entitlements[key] else { return false }
            // Missing/explicit false is acceptable; unknown types fail closed.
            return (value as? NSNumber)?.boolValue != false
        })
        let identity = PeerCodeIdentity(identifier: identifier,
            teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String,
            cdHash: hash, executablePath: executable.path,
            // Public CSCommon.h kSecCodeSignatureAdhoc = 0x0002 is not
            // imported by Swift. Dynamic requirement validation remains separate.
            isAdHoc: flags.uint32Value & 0x0002 != 0,
            // Public CSCommon.h kSecCodeSignatureRuntime = 0x10000.
            hardenedRuntime: flags.uint32Value & 0x10000 != 0,
            injectionExceptions: injectionExceptions)
        return (identity, hash)
    }
}
#endif

#if os(Linux)
/// Mirror of the C `struct ucred` (pid/uid/gid 32-bit triple). Swift's
/// Glibc overlay does not export `ucred`, so this stands in; three
/// 4-byte ints admit no padding, and the getsockopt length check below
/// pins the 12-byte ABI at every call.
private struct LinuxSocketCredentials {
    var pid: pid_t
    var uid: uid_t
    var gid: gid_t
}

/// Linux AF_UNIX peer credentials. `SO_PEERCRED` is kernel-attested at
/// `connect` time and cannot be spoofed by the peer; the only check left
/// to us is same-user (the socket file mode is advisory once bound).
public enum LinuxSocketPeerCapture {
    public static func capture(fd: Int32) throws -> (processID: Int32, effectiveUserID: UInt32) {
        var cred = LinuxSocketCredentials(pid: 0, uid: 0, gid: 0)
        var length = socklen_t(MemoryLayout<LinuxSocketCredentials>.size)
        let result = withUnsafeMutablePointer(to: &cred) { ptr in
            getsockopt(fd, SOL_SOCKET, SO_PEERCRED, ptr, &length)
        }
        guard result == 0, length == socklen_t(MemoryLayout<LinuxSocketCredentials>.size),
              cred.pid > 0, cred.uid == getuid() else {
            throw PeerAuthenticationError.missingPeerEvidence
        }
        return (processID: cred.pid, effectiveUserID: cred.uid)
    }
}
#endif
