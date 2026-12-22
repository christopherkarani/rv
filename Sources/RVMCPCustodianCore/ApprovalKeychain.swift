#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Security)
import Security
#endif
import Synchronization
import RVDomain
import RVFileStore
import RVIsolation
import RVMCP

/// How the macOS approvals key is stored. A silent `SecItemCopyMatching`
/// (authentication UI fail) is not a successful read. Linux does not use this.
enum ApprovalKeyProtection {
    static let requiresUserPresence = true
    static let usesDataProtectionKeychain = true
    static let allowsSilentCopy = false
}

/// Whether a data-protection keychain item may be used as rv's approvals key.
/// The access-control constraint dictionary records
/// `kSecAccessControlUserPresence` as `cpo`, nested under `od`. An item with
/// no such constraint is not adopted. `pkofn` is an OR (k-of-n) policy: cpo
/// inside it does not by itself require user presence, so that item is not
/// adopted either. The dictionary has no public accessor, so the live check
/// is behavioral: an item that copies without authentication UI does not
/// require user presence, whatever its constraints claim.
enum ApprovalKeyAccess {
    static let userPresenceConstraint = "cpo"
    static let orConstraint = "pkofn"

    enum Item: Equatable {
        case absent
        case unreadable
        case noAccessControl
        case constraints(userPresence: Bool)
    }

    enum Adoption: Equatable {
        case absent
        case accept
        /// Not rv's key. Delete it so a later create can store one that requires user presence.
        case rejectAndDelete
        /// Do not adopt the secret. Leave the item in place.
        case rejectKeep
    }

    static func requiresUserPresence(_ constraints: [String: Any]?) -> Bool {
        guard let constraints, allowsPresenceBypass(constraints) == false else { return false }
        if constraints[userPresenceConstraint] != nil { return true }
        guard let operation = constraints["od"] as? [String: Any] else { return false }
        return operation[userPresenceConstraint] != nil
    }

    /// `pkofn` lets one listed constraint authorize the copy. A policy that
    /// contains cpo and anything else can succeed without user presence.
    static func allowsPresenceBypass(_ constraints: [String: Any]) -> Bool {
        if constraints[orConstraint] != nil { return true }
        if let operation = constraints["od"] as? [String: Any], operation[orConstraint] != nil { return true }
        return false
    }

    static func adoption(_ item: Item) -> Adoption {
        switch item {
        case .absent: .absent
        case .unreadable: .rejectKeep
        case .noAccessControl: .rejectAndDelete
        case .constraints(let userPresence): userPresence ? .accept : .rejectAndDelete
        }
    }

    /// Flattens one level of a keychain constraint dictionary. Non-dictionaries yield [:].
    static func stringKeyed(_ value: Any?) -> [String: Any] {
        guard let dictionary = value as? NSDictionary else { return [:] }
        var parsed: [String: Any] = [:]
        for case let key as String in dictionary.allKeys {
            if let nested = dictionary[key] as? NSDictionary {
                var inner: [String: Any] = [:]
                for case let child as String in nested.allKeys {
                    if let nestedValue = nested[child] { inner[child] = nestedValue }
                }
                parsed[key] = inner
            } else if let stored = dictionary[key] {
                parsed[key] = stored
            }
        }
        return parsed
    }

    /// What `read` does with one copied item. `accept` from `adoption` is the
    /// ACL only. A cpo item still is not the signing secret unless it is the
    /// key rv enrolled.
    enum Disposition: Equatable {
        case absent
        case accept
        case rejectAndDelete
        case rejectPlanted
        case rejectKeep
    }

    static func disposition(
        secret: Data?, anchor: [UInt8]?, pinnedFingerprint: String?, item: Item, configDirectory: URL
    ) -> Disposition {
        switch adoption(item) {
        case .absent: return .absent
        case .rejectKeep: return .rejectKeep
        case .rejectAndDelete: return .rejectAndDelete
        case .accept:
            guard let secret, let anchor, let pinnedFingerprint,
                signer(secret: secret, anchor: anchor, pinnedFingerprint: pinnedFingerprint, configDirectory: configDirectory) != nil
            else { return .rejectPlanted }
            return .accept
        }
    }

    /// The signing secret for one copied item. `anchor` and `pinnedFingerprint`
    /// come from the keychain seal item, not from disk. The enrollment file
    /// must match that pair, and the secret's own fingerprint must be the one
    /// the seal item pinned. Rewriting `approvals.anchor` or `approvals.enrollment`
    /// cannot change either value.
    static func signer(secret: Data, anchor: [UInt8], pinnedFingerprint: String, configDirectory: URL) -> MCPSigner? {
        ApprovalKeyAnchor.remove(configDirectory)
        guard anchor.count == 32, pinnedFingerprint.count == 64,
            let text = String(data: secret, encoding: .utf8),
            let key = MCPHex.decode(Array(text.utf8)), key.count == 32,
            ApprovalKeyMAC.equal(RVDigest.sha256Hex(key), pinnedFingerprint),
            let enrollment = ApprovalKeyEnrollment.load(configDirectory),
            enrollment.binds(key: key, anchor: anchor)
        else { return nil }
        return MCPSigner(key: key)
    }

    /// Constraints dictionary from a copied item, for callers that do not have a SecAccessControl.
    static func item(from constraints: [String: Any]?) -> Item {
        guard let constraints, constraints.isEmpty == false else { return .noAccessControl }
        return .constraints(userPresence: requiresUserPresence(constraints))
    }

    static func adoptedSigner(
        secret: Data, anchor: [UInt8]?, pinnedFingerprint: String?, constraints: [String: Any]?, configDirectory: URL
    ) -> MCPSigner? {
        guard case .accept = disposition(
            secret: secret, anchor: anchor, pinnedFingerprint: pinnedFingerprint, item: item(from: constraints),
            configDirectory: configDirectory)
        else { return nil }
        guard let anchor, let pinnedFingerprint else { return nil }
        return signer(
            secret: secret, anchor: anchor, pinnedFingerprint: pinnedFingerprint, configDirectory: configDirectory)
    }
}

/// Commitment that an approvals key matches the seal key held in the keychain.
/// The file stores a fingerprint and a seal. It does not store the MAC key or
/// the seal key. Rewriting it cannot enroll a different keychain secret.
struct ApprovalKeyEnrollment: Equatable {
    var fingerprint: String
    var seal: String

    static func issue(key: [UInt8], anchor: [UInt8]) -> ApprovalKeyEnrollment? {
        guard key.count == 32, anchor.count == 32 else { return nil }
        let fingerprint = RVDigest.sha256Hex(key)
        let seal = MCPHex.encode(RVDigest.hmacSHA256(key: anchor, message: Array(fingerprint.utf8)))
        return ApprovalKeyEnrollment(fingerprint: fingerprint, seal: seal)
    }

    func binds(key: [UInt8], anchor: [UInt8]) -> Bool {
        guard key.count == 32, anchor.count == 32 else { return false }
        let fingerprint = RVDigest.sha256Hex(key)
        guard ApprovalKeyMAC.equal(self.fingerprint, fingerprint) else { return false }
        let seal = MCPHex.encode(RVDigest.hmacSHA256(key: anchor, message: Array(fingerprint.utf8)))
        return ApprovalKeyMAC.equal(self.seal, seal)
    }

    static func url(_ configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent("approvals.enrollment")
    }

    func save(configDirectory: URL) -> Bool {
        let root = JSONValue.object([
            "version": .int(1),
            "fingerprint": .string(fingerprint),
            "seal": .string(seal),
        ])
        return OwnerOnlyFile.write(Data(root.compactText.utf8), to: Self.url(configDirectory))
    }

    static func load(_ configDirectory: URL) -> ApprovalKeyEnrollment? {
        guard case .success(let data?) = OwnerOnlyFile.read(url(configDirectory), maximumBytes: 4096),
            let root = try? JSONValue.parse(data),
            root["version"]?.intValue == 1,
            let fingerprint = root["fingerprint"]?.stringValue,
            let seal = root["seal"]?.stringValue,
            fingerprint.count == 64, seal.count == 64
        else { return nil }
        return ApprovalKeyEnrollment(fingerprint: fingerprint, seal: seal)
    }

    static func remove(_ configDirectory: URL) {
        unlink(url(configDirectory).path)
    }
}

/// Seal key for the macOS approvals enrollment. It is not the MAC key, and it
/// is not written here. `approvals.anchor` is leftover key material: `load`
/// does not return it, `save` does not write it, and `remove` deletes the file
/// without reading it. A process that can rewrite this directory cannot mint
/// a seal for a keychain secret it chose.
enum ApprovalKeyAnchor {
    static func url(_ configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent("approvals.anchor")
    }

    static func save(_ anchor: [UInt8], configDirectory: URL) -> Bool {
        _ = anchor
        _ = configDirectory
        return false
    }

    static func load(_ configDirectory: URL) -> [UInt8]? {
        _ = configDirectory
        return nil
    }

    static func remove(_ configDirectory: URL) {
        unlink(url(configDirectory).path)
    }
}

extension ApprovalKeyAccess {
    /// The enrollment file is gone but the keychain pair is whole. The pair
    /// alone decides: the seal item pins this key's fingerprint, both items
    /// live in rv's access group, and both needed the person present to be
    /// read. Clearing `~/.config/rv` (an uninstall, a reset) removes the
    /// file and leaves the keychain, and `create` will not replace a key it
    /// found; without this the key could never sign again and every trust
    /// asked again forever. Only an absent file is written: one that is
    /// present and does not bind the pair still fails closed in `signer`.
    static func restoreMissingEnrollment(
        secret: Data, anchor: [UInt8], pinnedFingerprint: String, configDirectory: URL
    ) -> Bool {
        guard case .success(nil) = OwnerOnlyFile.read(ApprovalKeyEnrollment.url(configDirectory), maximumBytes: 4096),
            anchor.count == 32, pinnedFingerprint.count == 64,
            let text = String(data: secret, encoding: .utf8),
            let key = MCPHex.decode(Array(text.utf8)), key.count == 32,
            ApprovalKeyMAC.equal(RVDigest.sha256Hex(key), pinnedFingerprint),
            let enrollment = ApprovalKeyEnrollment.issue(key: key, anchor: anchor)
        else { return false }
        return enrollment.save(configDirectory: configDirectory)
    }
}

/// The newest mcp.json and tool-pin signatures the custodian made or
/// checked with the approvals key, so checking the same one again does not
/// need the person present. Checking is not approving: it only answers
/// whether a signature the caller already holds is rv's. Before this,
/// every check read the user-presence key, so every box start and every
/// `rv mcp serve` asked for Touch ID just to check mcp.json.
///
/// Only `.mcpJSON` (mcp.json and the tool pins). Grants, codes and argument
/// keys are used up or bound to one request and always read the key.
/// One entry per slot (the purpose and every field but the digest), so an
/// older signed file put back by someone else is not the newest and asks
/// again. The store is a keychain item in the custodian's own access
/// group (no other program reads or writes it), written only right after
/// the presence key made or checked that signature. `keyID` names the key
/// the entries were made with; a different key starts the store over.
enum ApprovalCheckedMACs {
    static let cachedPurposes: Set<MCPMACPurpose> = [.mcpJSON]
    static let maximumEntries = 64

    /// The newest signature for a slot and the digest it signs.
    struct Entry: Equatable {
        var mac: String
        var digest: String
    }

    struct Store: Equatable {
        var keyID: String
        var entries: [String: Entry]
    }

    static func keyID(_ signer: MCPSigner) -> String {
        signer.mac("rv.approvals-key-id", [])
    }

    /// Nil for purposes that are never cached, or no digest to keep apart.
    /// Netstring-encoded (`length:field`), so field boundaries count.
    static func slot(_ purpose: MCPMACPurpose, _ fields: [String]) -> String? {
        guard cachedPurposes.contains(purpose), fields.isEmpty == false else { return nil }
        let text = ([purpose.rawValue] + fields.dropLast()).map { "\($0.utf8.count):\($0)" }.joined()
        return RVDigest.sha256Hex(Array(text.utf8))
    }

    static func encode(_ store: Store) -> Data {
        let lines = ["key \(store.keyID)"] + store.entries.keys.sorted().compactMap { slot in
            store.entries[slot].map { "\(slot) \($0.mac) \($0.digest)" }
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    static func decode(_ data: Data?) -> Store? {
        guard let data, let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.split(separator: "\n").map(String.init)
        guard lines.isEmpty == false, lines[0].hasPrefix("key ") else { return nil }
        let keyID = String(lines.removeFirst().dropFirst(4))
        guard keyID.count == 64 else { return nil }
        var entries: [String: Entry] = [:]
        for line in lines {
            let parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, parts[0].count == 64, parts[1].count == 64, parts[2].isEmpty == false else { return nil }
            entries[parts[0]] = Entry(mac: parts[1], digest: parts[2])
        }
        return Store(keyID: keyID, entries: entries)
    }

    /// True only when `candidate` is the newest signature kept for its slot
    /// and it was made over these exact fields (the content's digest).
    static func matches(_ store: Store?, candidate: String, purpose: MCPMACPurpose, fields: [String]) -> Bool {
        guard let store, let slot = slot(purpose, fields), let digest = fields.last, let kept = store.entries[slot]
        else { return false }
        return ApprovalKeyMAC.equal(kept.mac, candidate) && ApprovalKeyMAC.equal(kept.digest, digest)
    }

    /// `store` with `mac` as the newest for its slot, made with `keyID`.
    /// Nil when the purpose is never cached, nothing changes, the store
    /// belongs to another key (only a new key's `create` starts it over),
    /// or `replace` is false and the slot already holds a signature: only a
    /// fresh signing moves a slot, never a check of an older one.
    static func recording(
        _ mac: String, purpose: MCPMACPurpose, fields: [String], keyID: String, in store: Store?, replace: Bool = true
    ) -> Store? {
        guard let slot = slot(purpose, fields), let digest = fields.last, digest.isEmpty == false,
            digest.contains(where: \.isWhitespace) == false, mac.count == 64, keyID.count == 64
        else { return nil }
        if let store, store.keyID != keyID { return nil }
        if replace == false, store?.entries[slot] != nil { return nil }
        var next = store ?? Store(keyID: keyID, entries: [:])
        let entry = Entry(mac: mac, digest: digest)
        guard next.entries[slot] != entry || next != store else { return nil }
        next.entries[slot] = entry
        if next.entries.count > maximumEntries { next.entries = [slot: entry] }
        return next
    }
}

/// The custodian's mac/verify over the approvals key and the checked
/// store, with the keychain injected so it runs in tests on any platform.
struct ApprovalCheckedSigning: Sendable {
    /// Reads the presence key (asks the person).
    var load: @Sendable () -> MCPSigner?
    var loadOrCreate: @Sendable () -> MCPSigner?
    /// Prompt-free: the key item exists and its enrollment file binds.
    var keyEnrolled: @Sendable () -> Bool
    /// Prompt-free.
    var readChecked: @Sendable () -> ApprovalCheckedMACs.Store?
    var writeChecked: @Sendable (ApprovalCheckedMACs.Store) -> Void

    func mac(_ purpose: MCPMACPurpose, _ fields: [String], createIfMissing: Bool) -> String? {
        guard let signer = createIfMissing ? loadOrCreate() : load() else { return nil }
        let mac = signer.mac(purpose.rawValue, fields)
        remember(mac, signer: signer, purpose: purpose, fields: fields, replace: true)
        return mac
    }

    func verify(_ candidate: String?, _ purpose: MCPMACPurpose, _ fields: [String]) -> MCPMACVerdict {
        if let candidate, let slot = ApprovalCheckedMACs.slot(purpose, fields), keyEnrolled(),
            let store = readChecked(), store.entries[slot] != nil
        {
            // The slot holds the newest signature rv made: this one is it,
            // or it is an older one put back, which never passes.
            return ApprovalCheckedMACs.matches(store, candidate: candidate, purpose: purpose, fields: fields)
                ? .valid : .forged
        }
        guard let signer = load() else { return .noKey }
        guard let candidate, signer.verify(candidate, purpose.rawValue, fields) else { return .forged }
        remember(candidate, signer: signer, purpose: purpose, fields: fields, replace: false)
        return .valid
    }

    private func remember(_ mac: String, signer: MCPSigner, purpose: MCPMACPurpose, fields: [String], replace: Bool) {
        guard ApprovalCheckedMACs.slot(purpose, fields) != nil,
            let next = ApprovalCheckedMACs.recording(
                mac, purpose: purpose, fields: fields, keyID: ApprovalCheckedMACs.keyID(signer), in: readChecked(),
                replace: replace)
        else { return }
        writeChecked(next)
    }
}

enum ApprovalKeyMAC {
    static func equal(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count, left.isEmpty == false else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

#if os(macOS)
/// Keychain item for `rv.approvals` / `hmac-key`. Creating it sets a
/// user-presence access control on the data-protection keychain, so another
/// process cannot copy the key without the user authenticating. A planted
/// data-protection item is not the signing secret: cpo without rv's
/// enrollment is deleted and not returned, and an OR policy (`pkofn`) is
/// not user presence.
enum ApprovalKeychain {
    /// Custodian-internal MAC domain for the post-enrollment key check. It is
    /// deliberately not an `MCPMACPurpose`, so it can never arrive over the wire.
    static let enrollmentCheckPurpose = "enrollment"

    /// This process's keychain access group: its own code-signing team
    /// prefix plus the custodian suffix. Only a build signed into the
    /// custodian app (provisioned for that group) can address the item;
    /// an ad-hoc or team-less build resolves nil and every live operation
    /// fails closed instead of touching some other process's store.
    static func ownAccessGroup() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var raw: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &raw) == errSecSuccess,
            let info = raw as? [String: Any],
            let team = info[kSecCodeInfoTeamIdentifier as String] as? String, team.isEmpty == false
        else { return nil }
        return "\(team).\(MCPCustodianWire.accessGroupSuffix)"
    }

    static var liveAccessGroup: String? { ownAccessGroup() }

    static func newKeyBytes() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in generator.next() }
    }

    /// What one promptable read of the key ended in. `cancelled`: the
    /// person said no, so nothing else in this operation may ask again.
    enum KeyRead {
        case signer(MCPSigner)
        case cancelled
        case unusable
    }

    static func read(configDirectory: URL) -> MCPSigner? {
        if case .signer(let signer) = readOutcome(configDirectory: configDirectory) { return signer }
        return nil
    }

    static func readOutcome(configDirectory: URL) -> KeyRead {
        deleteUnprotectedItem()
        deleteUnprotectedItem(account: MCPApprovalKeyIdentity.anchorAccount)
        guard protectedStoreEnabled, liveAccessGroup != nil else { return .unusable }
        switch copyProtectedItem(account: MCPApprovalKeyIdentity.keychainAccount) {
        case .absent, .failed:
            return .unusable
        case .cancelled:
            return .cancelled
        case .item(let data, let inspection):
            switch ApprovalKeyAccess.adoption(inspection) {
            case .rejectAndDelete:
                deleteProtectedItem()
                return .unusable
            case .absent, .rejectKeep:
                return .unusable
            case .accept:
                switch copyAnchor() {
                case .failed:
                    return .unusable
                case .cancelled:
                    return .cancelled
                case .absent:
                    // The key item requires presence but its seal item is
                    // gone. Fail closed without deleting: destroying the key
                    // here would void every grant and signature on a read.
                    return .unusable
                case .value(let anchor, let pinnedFingerprint):
                    // A cleared config directory leaves the pair whole and
                    // the file gone: write back the file the pair implies.
                    _ = ApprovalKeyAccess.restoreMissingEnrollment(
                        secret: data, anchor: anchor, pinnedFingerprint: pinnedFingerprint,
                        configDirectory: configDirectory)
                    // Enrollment mismatch also fails closed without deleting.
                    // The only item `read` deletes is one that provably does
                    // not require user presence, which cannot be rv's key.
                    guard let signer = ApprovalKeyAccess.signer(
                        secret: data, anchor: anchor, pinnedFingerprint: pinnedFingerprint, configDirectory: configDirectory)
                    else { return .unusable }
                    return .signer(signer)
                }
            }
        }
    }

    private enum ProtectedCopy {
        case absent
        case failed
        case cancelled
        case item(Data, ApprovalKeyAccess.Item)
    }

    private enum AnchorCopy {
        case absent
        case failed
        case cancelled
        case value([UInt8], String)
    }

    /// The seal key from the data-protection item. A missing or non-presence
    /// item is `.absent` (not a seal). A cancelled prompt is `.cancelled`.
    private static func copyAnchor() -> AnchorCopy {
        switch copyProtectedItem(account: MCPApprovalKeyIdentity.anchorAccount) {
        case .absent:
            return .absent
        case .failed:
            return .failed
        case .cancelled:
            return .cancelled
        case .item(let data, let inspection):
            switch ApprovalKeyAccess.adoption(inspection) {
            case .accept:
                guard let text = String(data: data, encoding: .utf8), text.count == 128,
                    let anchor = MCPHex.decode(Array(text.prefix(64).utf8)), anchor.count == 32
                else { return .absent }
                let pinned = String(text.suffix(64))
                guard MCPHex.decode(Array(pinned.utf8))?.count == 32 else { return .absent }
                return .value(anchor, pinned)
            case .rejectAndDelete:
                deleteProtectedItem(account: MCPApprovalKeyIdentity.anchorAccount)
                return .absent
            case .absent, .rejectKeep:
                return .failed
            }
        }
    }

    /// One copy returns the secret and the access-control attributes together.
    /// The secret is discarded unless those attributes require user presence.
    private static func copyProtectedItem(account: String) -> ProtectedCopy {
        var result: AnyObject?
        let status = SecItemCopyMatching(readQuery(account: account, accessGroup: liveAccessGroup) as CFDictionary, &result)
        if status == errSecItemNotFound { return .absent }
        if status == errSecUserCanceled { return .cancelled }
        #if canImport(LocalAuthentication)
        // The context is authenticated from here on, whatever is done with
        // the item: start the reuse window now, not when the sheet opened.
        if status == errSecSuccess { authWindow.authenticated() }
        #endif
        guard status == errSecSuccess, let result else { return .failed }
        let attributes: [String: Any]
        if let dict = result as? [String: Any] {
            attributes = dict
        } else if let dictionary = result as? NSDictionary {
            attributes = ApprovalKeyAccess.stringKeyed(dictionary)
        } else {
            return .failed
        }
        guard let data = attributes[kSecValueData as String] as? Data else { return .failed }
        return .item(data, inspection(of: attributes, account: account))
    }

    /// The constraint dictionary behind a `SecAccessControl` has no public
    /// accessor, so presence is judged behaviorally: copy the same item's
    /// data with authentication UI failed. (Attributes-only copies may not
    /// engage the ACL, so the probe asks for data and discards it.) Success
    /// means the item does not require the user (no `cpo`, or a `pkofn`
    /// bypass); an interaction/auth failure means it does. Anything else is
    /// unreadable and the item is kept.
    private static func inspection(of attributes: [String: Any], account: String) -> ApprovalKeyAccess.Item {
        guard attributes[kSecAttrAccessControl as String] != nil else { return .noAccessControl }
        var probe = copyQuery(silent: true, account: account, accessGroup: liveAccessGroup)
        probe[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        switch SecItemCopyMatching(probe as CFDictionary, &result) {
        case errSecSuccess:
            return .constraints(userPresence: false)
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            return .constraints(userPresence: true)
        default:
            return .unreadable
        }
    }

    /// `afterRead`: the caller has just read and found no usable key, so
    /// this does not read (and ask) again.
    static func create(configDirectory: URL, afterRead: Bool = false) -> MCPSigner? {
        if afterRead == false, let signer = read(configDirectory: configDirectory) { return signer }
        // The MAC-key item is still present: the person cancelled the prompt,
        // or its ACL could not be read. Do not replace a key we did not inspect.
        if protectedItemExists() != false { return nil }
        deleteUnprotectedItem()
        deleteUnprotectedItem(account: MCPApprovalKeyIdentity.anchorAccount)
        deleteProtectedItem(account: MCPApprovalKeyIdentity.anchorAccount)
        ApprovalKeyAnchor.remove(configDirectory)
        // A new key: nothing checked under the old one stays checked.
        guard deleteChecked() else { return nil }
        let raw = newKeyBytes()
        let anchor = newKeyBytes()
        guard protectedStoreEnabled, let accessGroup = liveAccessGroup,
            let enrollment = ApprovalKeyEnrollment.issue(key: raw, anchor: anchor),
            let keyQuery = addQuery(value: Data(MCPHex.encode(raw).utf8), accessGroup: accessGroup),
            let anchorQuery = addQuery(
                value: Data((MCPHex.encode(anchor) + RVDigest.sha256Hex(raw)).utf8),
                account: MCPApprovalKeyIdentity.anchorAccount, accessGroup: accessGroup),
            SecItemAdd(keyQuery as CFDictionary, nil) == errSecSuccess,
            SecItemAdd(anchorQuery as CFDictionary, nil) == errSecSuccess,
            enrollment.save(configDirectory: configDirectory)
        else {
            deleteProtectedItem()
            deleteProtectedItem(account: MCPApprovalKeyIdentity.anchorAccount)
            ApprovalKeyEnrollment.remove(configDirectory)
            ApprovalKeyAnchor.remove(configDirectory)
            return nil
        }
        guard let signer = read(configDirectory: configDirectory),
            let expected = MCPSigner(key: raw),
            signer.mac(enrollmentCheckPurpose, ["check"]) == expected.mac(enrollmentCheckPurpose, ["check"])
        else {
            deleteProtectedItem()
            deleteProtectedItem(account: MCPApprovalKeyIdentity.anchorAccount)
            ApprovalKeyEnrollment.remove(configDirectory)
            ApprovalKeyAnchor.remove(configDirectory)
            return nil
        }
        return signer
    }

    /// Prompt-free enrollment state: the silent existence query plus the
    /// enrollment file. An item that exists without its enrollment cannot
    /// be judged enrolled, and a failed query cannot be judged at all.
    static func keyStatus(configDirectory: URL) -> MCPApprovalKeyStatus {
        switch protectedItemExists() {
        case .none: .unavailable
        case .some(false): .notEnrolled
        case .some(true): ApprovalKeyEnrollment.load(configDirectory) == nil ? .unavailable : .enrolled
        }
    }

    /// True when the data-protection item is present. False when it is not.
    /// Nil when the query failed. Authentication UI is fail, so this does not
    /// return the secret and does not prompt.
    static func protectedItemExists() -> Bool? {
        guard let accessGroup = liveAccessGroup else { return nil }
        var result: AnyObject?
        let status = SecItemCopyMatching(existenceQuery(accessGroup: accessGroup) as CFDictionary, &result)
        if status == errSecItemNotFound { return false }
        if status == errSecSuccess || status == errSecInteractionNotAllowed { return true }
        return nil
    }

    @diagnose(DeprecatedDeclaration, as: warning, reason: "kSecUseAuthenticationUIFail keeps the probe silent; moving to LAContext.interactionNotAllowed changes a security path and needs its own change and proof")
    static func existenceQuery(
        account: String = MCPApprovalKeyIdentity.keychainAccount, accessGroup: String?
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: MCPApprovalKeyIdentity.keychainService,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    static var protectedStoreEnabled: Bool {
        ApprovalKeyProtection.requiresUserPresence && ApprovalKeyProtection.usesDataProtectionKeychain
            && ApprovalKeyProtection.allowsSilentCopy == false
    }

    static var liveUsesSilentCopy: Bool { ApprovalKeyProtection.allowsSilentCopy }

    static func addQuery(
        value: Data, account: String = MCPApprovalKeyIdentity.keychainAccount, accessGroup: String?
    ) -> [String: Any]? {
        guard protectedStoreEnabled, let accessGroup else { return nil }
        var error: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlocked, .userPresence, &error)
        else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: MCPApprovalKeyIdentity.keychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: value,
            kSecAttrAccessControl as String: control,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }

    /// `silent` is the second-process copy that must not succeed. The live
    /// read leaves authentication UI at its default, which prompts.
    @diagnose(DeprecatedDeclaration, as: warning, reason: "kSecUseAuthenticationUIFail keeps the probe silent; moving to LAContext.interactionNotAllowed changes a security path and needs its own change and proof")
    static func copyQuery(
        silent: Bool, account: String = MCPApprovalKeyIdentity.keychainAccount, accessGroup: String?
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: MCPApprovalKeyIdentity.keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        if silent {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        }
        return query
    }

    /// Live read. Attributes travel with the secret so the user-presence ACL
    /// is judged on the same item that would be adopted. Authentication UI
    /// stays at its default, which prompts.
    static func readQuery(
        account: String = MCPApprovalKeyIdentity.keychainAccount, accessGroup: String?
    ) -> [String: Any] {
        var query = copyQuery(silent: false, account: account, accessGroup: accessGroup)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        #if canImport(LocalAuthentication)
        query[kSecUseAuthenticationContext as String] = authWindow.current()
        #endif
        return query
    }

    #if canImport(LocalAuthentication)
    /// One authentication context for every promptable read, with a hard
    /// reuse window: a burst of reads inside one operator flow (onboard:
    /// key + anchor per read, several reads in seconds) prompts once, not
    /// 3-7 times. The silent ACL probe deliberately never uses this
    /// context, so presence detection is unchanged. An evaluated
    /// LAContext stays authenticated until invalidated, so the window is
    /// enforced here: `authReuseDuration` after the person first answers for it
    /// it is invalidated and replaced, and `resetAuthContext()` ends it
    /// early. The window is process-wide, not per-client: callers are
    /// only the pinned CLI peer, but any of its operations inside the
    /// window can reuse a prompt another one earned. Operations that must
    /// authenticate for themselves (trust, import) reset it right before
    /// the key use they are authorizing.
    static let authReuseDuration: TimeInterval = 30
    private static let authWindow = AuthContextWindow(duration: .seconds(authReuseDuration))

    /// Ends the reuse window (invalidates the authenticated context), so
    /// the next promptable read authenticates fresh.
    static func resetAuthContext(reason: String? = nil) {
        authWindow.reset(reason: reason)
    }
    #endif

    /// Removes a pre-presence item from the file-based login keychain. Delete
    /// does not return the secret. The data-protection item is a different store.
    static func deleteUnprotectedItem(account: String = MCPApprovalKeyIdentity.keychainAccount) {
        SecItemDelete(unprotectedDeleteQuery(account: account) as CFDictionary)
    }

    /// Legacy-keychain scope must be explicit: an unflagged delete also
    /// matches the data-protection item (observed live: the delete in
    /// `read` destroyed the key `create` had just added, so the read-back
    /// copy reported the item missing and enrollment always failed).
    static func unprotectedDeleteQuery(
        account: String = MCPApprovalKeyIdentity.keychainAccount
    ) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: MCPApprovalKeyIdentity.keychainService,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: false,
        ]
    }

    static func deleteQuery(
        account: String = MCPApprovalKeyIdentity.keychainAccount, accessGroup: String?
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: MCPApprovalKeyIdentity.keychainService,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    /// Removes a data-protection item that is not rv's user-presence key.
    /// Without an access group the item cannot be addressed; do nothing.
    static func deleteProtectedItem(account: String = MCPApprovalKeyIdentity.keychainAccount) {
        guard let accessGroup = liveAccessGroup else { return }
        SecItemDelete(deleteQuery(account: account, accessGroup: accessGroup) as CFDictionary)
    }
}

extension ApprovalKeychain {
    /// The keychain item behind `ApprovalCheckedMACs`. No user presence
    /// (read silently), this device only, in the approvals access group.
    static let checkedAccount = "checked-macs"

    @diagnose(DeprecatedDeclaration, as: warning, reason: "kSecUseAuthenticationUIFail keeps the read silent; moving to LAContext.interactionNotAllowed changes a security path and needs its own change and proof")
    static func readChecked() -> ApprovalCheckedMACs.Store? {
        guard let accessGroup = liveAccessGroup else { return nil }
        var query = deleteQuery(account: checkedAccount, accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return ApprovalCheckedMACs.decode(result as? Data)
    }

    /// Set when a write and the delete after it both failed: the store
    /// may hold an older entry, so nothing is taken from it again in this
    /// process (every check reads the key, as before).
    private static let checkedUnsure = Mutex(false)

    static func checkedTrusted() -> Bool { checkedUnsure.withLock { $0 } == false }

    static func writeChecked(_ store: ApprovalCheckedMACs.Store) {
        guard let accessGroup = liveAccessGroup else { return }
        let match = deleteQuery(account: checkedAccount, accessGroup: accessGroup)
        let data = ApprovalCheckedMACs.encode(store)
        let update = [kSecValueData as String: data] as CFDictionary
        var status = SecItemUpdate(match as CFDictionary, update)
        if status == errSecItemNotFound {
            var add = match
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess, deleteChecked() == false {
            checkedUnsure.withLock { $0 = true }
        }
    }

    /// False when the store could not be removed: a new key must not start
    /// next to signatures checked under the old one.
    static func deleteChecked() -> Bool {
        guard let accessGroup = liveAccessGroup else { return true }
        let status = SecItemDelete(deleteQuery(account: checkedAccount, accessGroup: accessGroup) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

extension MCPApprovalSigning {
    /// Custodian-side signing over the data-protection keychain item.
    /// Making a MAC reads the item fresh (one user-presence prompt per
    /// operation, shared inside the reuse window). Checking the newest
    /// mcp.json or tool-pin signature the custodian already made or checked
    /// does not ask (`ApprovalCheckedMACs`); any other check reads the item
    /// as before.
    /// `status` never prompts. Key bytes exist only inside this adapter's
    /// signer loads, and this adapter exists only in the custodian —
    /// clients never link it.
    public static func custodianKeychain(configDirectory: URL) -> MCPApprovalSigning {
        let load: @Sendable () -> MCPSigner? = { ApprovalKeychain.read(configDirectory: configDirectory) }
        let loadOrCreate: @Sendable () -> MCPSigner? = {
            switch ApprovalKeychain.readOutcome(configDirectory: configDirectory) {
            case .signer(let signer): signer
            // The person said no: do not ask again to make a key.
            case .cancelled: nil
            case .unusable: ApprovalKeychain.create(configDirectory: configDirectory, afterRead: true)
            }
        }
        let checked = ApprovalCheckedSigning(
            load: load, loadOrCreate: loadOrCreate,
            keyEnrolled: {
                ApprovalKeychain.checkedTrusted()
                    && ApprovalKeychain.keyStatus(configDirectory: configDirectory) == .enrolled
            },
            readChecked: { ApprovalKeychain.readChecked() },
            writeChecked: { ApprovalKeychain.writeChecked($0) })
        return MCPApprovalSigning(
            honorsGrants: true,
            status: { ApprovalKeychain.keyStatus(configDirectory: configDirectory) },
            mac: { purpose, fields, createIfMissing in checked.mac(purpose, fields, createIfMissing: createIfMissing) },
            verify: { candidate, purpose, fields in checked.verify(candidate, purpose, fields) },
            beginFreshAuth: { ApprovalKeychain.resetAuthContext() },
            beginFreshAuthSaying: { ApprovalKeychain.resetAuthContext(reason: $0) })
    }
}
#endif

#if canImport(LocalAuthentication)
/// An `LAContext` that is replaced once `duration` has elapsed since the
/// person first authenticated with it, because an evaluated context otherwise satisfies later
/// keychain queries until it is invalidated.
final class AuthContextWindow: Sendable {
    private struct State {
        var context: LAContext
        /// When the person first authenticated with this context.
        var firstUsed: ContinuousClock.Instant?
        /// When it was first handed out: a context nobody marked
        /// authenticated is still replaced after `unansweredLimit`.
        var handedOut: ContinuousClock.Instant?
    }

    static let unansweredLimit: Duration = .seconds(300)

    private let duration: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state: Mutex<State>

    init(duration: Duration, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.duration = duration
        self.now = now
        self.state = Mutex(State(context: Self.makeContext(duration), firstUsed: nil))
    }

    func current() -> LAContext {
        state.withLock { state in
            let instant = now()
            let expired = state.firstUsed.map { instant - $0 >= duration }
                ?? state.handedOut.map { instant - $0 >= Self.unansweredLimit } ?? false
            if expired {
                state.context.invalidate()
                state = State(context: Self.makeContext(duration), firstUsed: nil)
            }
            if state.handedOut == nil { state.handedOut = instant }
            return state.context
        }
    }

    /// The person answered the sheet for this context: the window runs
    /// from now. Counting from when the sheet opened made a sheet left up
    /// for over the window ask again right after it was answered.
    func authenticated() {
        state.withLock { state in
            if state.firstUsed == nil { state.firstUsed = now() }
        }
    }

    /// Ends the window. `reason` finishes the next sheet's sentence
    /// ("RVApprovals is trying to <reason>."), for that context only: the
    /// one after it says `defaultReason` again.
    func reset(reason: String? = nil) {
        state.withLock { state in
            state.context.invalidate()
            state = State(context: Self.makeContext(duration, reason: reason), firstUsed: nil)
        }
    }

    /// Without it the sheet says only "needs to authenticate to continue".
    static let defaultReason = "check an rv approval"

    private static func makeContext(_ duration: Duration, reason: String? = nil) -> LAContext {
        _ = duration
        let context = LAContext()
        context.localizedReason = reason ?? defaultReason
        // 0: a recent Touch ID unlock of the Mac must not stand in for the
        // sheet. A burst still asks once: it reuses this evaluated context.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        return context
    }
}
#endif
