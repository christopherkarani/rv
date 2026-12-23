import Foundation
import RVDomain
import RVFileStore
import RVHistory

public enum AllowlistStoreError: Error, Sendable, Equatable {
    case lockFailed
}

public struct AllowlistStore: Sendable {
    public var baseDirectory: URL

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    public var fileURL: URL {
        RVPolicyPaths.allowlistFile(inConfigDir: baseDirectory)
    }

    /// Fail-open load for evaluate. Symlink into `workspacePath` → empty. Invalid TOML → empty.
    /// The denylist fails closed instead: see `DenylistStore.loadSnapshot`.
    public func loadUserSnapshot(workspacePath: String?, now: Date) -> AllowlistSnapshot {
        let blocked = DenylistStore(baseDirectory: baseDirectory).loadSnapshot()
        switch loadForValidate(workspacePath: workspacePath) {
        case .missing, .symlinkIntoWorkspace, .invalid:
            return AllowlistSnapshot(entries: [], blocked: blocked)
        case .ok(let entries):
            return AllowlistSnapshot(
                entries: entries.filter { $0.isActive(at: now) },
                blocked: blocked
            )
        }
    }

    public enum LoadResult: Equatable, Sendable {
        case missing
        case symlinkIntoWorkspace
        case invalid(AllowlistParseError)
        case ok([AllowlistEntry])
    }

    public func loadForValidate(workspacePath: String?) -> LoadResult {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        if isSymlinkIntoWorkspace(url: url, workspacePath: workspacePath) {
            return .symlinkIntoWorkspace
        }
        guard let data = readRegularFile(url),
              let text = String(data: data, encoding: .utf8)
        else {
            return .invalid(.invalidTOML)
        }
        do {
            let entries = try AllowlistTOML.parse(text)
            return .ok(entries)
        } catch let error as AllowlistParseError {
            return .invalid(error)
        } catch {
            return .invalid(.invalidTOML)
        }
    }

    public func add(
        _ entry: AllowlistEntry,
        tty: TTYCapability,
        by authority: borrowing ChangeAuthority
    ) throws {
        guard allowsInteractiveAllowOnce(tty) else { throw AllowOnceError.ttyRequired }
        try mutate(by: authority) { entries in
            entries.append(entry)
        }
    }

    /// Dashboard Always-allow. No TTY. The preview confirm is the human.
    package func pin(_ entry: AllowlistEntry, by authority: borrowing ChangeAuthority) throws {
        try mutate(by: authority) { entries in
            if entries.contains(where: { $0.selector == entry.selector }) {
                return
            }
            entries.append(entry)
        }
    }

    /// The menu bar's Always allow (K2), and `rv unlock CODE --always` with
    /// a repo-scoped entry: leaves `entry`'s exact command
    /// allowed from now on, with `entry`'s bindings, and returns the entries
    /// as written. An entry with the same selector and bindings that never
    /// expires is kept as it is. One with the same selector that expires
    /// (or already has) or is legacy (unbound) is replaced, so an old row
    /// cannot stand in for the new answer. A permanent entry bound to
    /// another payload or wrapper is left beside it. All or nothing: the
    /// change is written only when `accept` passes the entries it would
    /// leave (so a command the blocklist still stops gets no dead entry).
    /// True when written, or already current, and accepted.
    package func pinExact(
        _ entry: AllowlistEntry, by authority: borrowing ChangeAuthority, accept: ([AllowlistEntry]) -> Bool
    ) throws -> Bool {
        var accepted = false
        try mutate(by: authority) { entries in
            var next = entries
            let current = next.contains {
                $0.selector == entry.selector && $0.expiresAt == nil
                    && $0.maskedPayloadDigest == entry.maskedPayloadDigest
                    && $0.invocationDigest == entry.invocationDigest
                    && $0.repo == entry.repo
            }
            if current == false {
                // Only a row for the same place: an exception in another
                // repo (or everywhere) stays as it is.
                next.removeAll {
                    $0.selector == entry.selector && $0.repo == entry.repo
                        && ($0.expiresAt != nil || ($0.maskedPayloadDigest == nil && $0.invocationDigest == nil))
                }
                next.append(entry)
            }
            accepted = accept(next)
            if accepted { entries = next }
        }
        return accepted
    }

    /// `rv protect <tool> allow "…"`: leaves `new` allowed. A row for the
    /// same rule or command in the same place is replaced, never doubled.
    /// A loosening, so it takes the owner's word.
    package func allow(
        _ new: [AllowlistEntry], by authority: borrowing ChangeAuthority
    ) throws(ProtectionWriteError) {
        do {
            try mutate(by: authority) { entries in
                entries.removeAll { old in new.contains { $0.selector == old.selector && $0.repo == old.repo } }
                entries += new
            }
        } catch let refusal as ConfigChangeUnrecorded {
            throw .unrecorded(refusal)
        } catch {
            throw .unwritable
        }
    }

    /// `rv protect <tool> stop "…"`: takes back the exceptions `isGone`
    /// names, and says how many. It only tightens, so it needs no owner.
    package func withdraw(
        by authority: borrowing ChangeAuthority, where isGone: (AllowlistEntry) -> Bool
    ) throws(ProtectionWriteError) -> Int {
        var removed = 0
        do {
            try mutate(by: authority) { entries in
                let before = entries.count
                entries.removeAll(where: isGone)
                removed = before - entries.count
            }
        } catch let refusal as ConfigChangeUnrecorded {
            throw .unrecorded(refusal)
        } catch {
            throw .unwritable
        }
        return removed
    }

    public func remove(
        matching ruleOrCommand: String,
        tty: TTYCapability,
        exactCommandAliases: [String] = [],
        by authority: borrowing ChangeAuthority
    ) throws -> Int {
        guard allowsInteractiveAllowOnce(tty) else { throw AllowOnceError.ttyRequired }
        let needle = ruleOrCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = Set(
            ([needle] + exactCommandAliases)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.isEmpty == false }
        )
        var removed = 0
        try mutate(by: authority) { entries in
            let before = entries.count
            entries.removeAll { entry in
                switch entry.selector {
                case .rule(let ruleID):
                    return ruleID.rawValue == needle
                        || ruleID.slashDisplay == needle
                        || parseAllowlistRuleID(needle) == ruleID
                case .exactCommand(let command):
                    return aliases.contains(command.rawValue)
                }
            }
            removed = before - entries.count
        }
        return removed
    }

    /// Callers enforce the TTY. Through `OwnerConfigFile` under
    /// `.allowlist.lock`: an existing `allowlist.toml` that cannot be read
    /// or parsed throws `OwnerConfigWriteError.unreadable` and nothing is
    /// written. Records `config.changed` (`allowlist`) write-ahead.
    private func mutate(
        by authority: borrowing ChangeAuthority, _ body: (inout [AllowlistEntry]) -> Void
    ) throws {
        let file = OwnerConfigFile<[AllowlistEntry]>(
            url: fileURL, lockURL: RVPolicyPaths.allowlistLockFile(inConfigDir: baseDirectory), empty: [],
            // swallow: nil makes OwnerConfigFile throw `unreadable` and write nothing
            parse: { data in String(data: data, encoding: .utf8).flatMap { try? AllowlistTOML.parse($0) } },
            render: { Data(AllowlistTOML.render($0).utf8) })
        do {
            try file.update(by: authority, audit: Self.changeEvent, mutate: body)
        } catch ExclusiveFileLock.LockError.lockFailed {
            throw AllowlistStoreError.lockFailed
        }
    }

    /// `config.changed` (`allowlist`): entry counts before and after and the
    /// selectors added or removed. Rule ids by name; an exact command only as
    /// `exact-command`, since its text can hold anything. Nil when no entry
    /// changed. Only removing entries tightens; any added or edited entry
    /// is an exception and loosens.
    static func changeEvent(from prior: [AllowlistEntry], to new: [AllowlistEntry]) -> AuditEvent? {
        guard prior != new else { return nil }
        func label(_ entry: AllowlistEntry) -> String {
            switch entry.selector {
            case .rule(let rule): rule.rawValue
            case .exactCommand: "exact-command"
            }
        }
        let added = new.filter { entry in prior.contains(entry) == false }.map(label)
        let removed = prior.filter { entry in new.contains(entry) == false }.map(label)
        var detail: [String: String] = [:]
        if added.isEmpty == false { detail["added"] = ConfigChangeAudit.list(added) }
        if removed.isEmpty == false { detail["removed"] = ConfigChangeAudit.list(removed) }
        return ConfigChangeAudit.setting(
            "allowlist", from: "\(prior.count) entries", to: "\(new.count) entries",
            direction: added.isEmpty ? .tightening : .loosening, detail: detail)
    }

    private func isSymlinkIntoWorkspace(url: URL, workspacePath: String?) -> Bool {
        guard let workspacePath, workspacePath.isEmpty == false else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        // A link flag that cannot be read counts as a link: the resolved
        // path below still decides.
        func mayBeLink(_ url: URL) -> Bool {
            do {
                return try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
            } catch {
                return true
            }
        }
        guard mayBeLink(url) || mayBeLink(url.deletingLastPathComponent()) else { return false }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        let workspace = URL(fileURLWithPath: workspacePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        if resolved == workspace { return true }
        let prefix = workspace.hasSuffix("/") ? workspace : workspace + "/"
        return resolved.hasPrefix(prefix)
    }
}
