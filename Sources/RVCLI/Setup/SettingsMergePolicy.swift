import Foundation
import RVDomain

/// Per-host data parameterizing `SettingsMergePolicy`. Per-host behavior
/// differences live here; shared occupancy-trap merge/inspect policy lives in
/// the module. Claude carries its v1 stale-legacy marker; Antigravity has no
/// legacy arm (`legacyFingerprint == nil` reads as never-stale).
struct SettingsMergeDescriptor: Sendable {
    /// Hook-list shape plus locate/strip/insert wiring for the engine.
    let wiring: HostWiringDescriptor
    let matchers: [String]
    let fileMatchers: [String]
    let hookType: String
    let timeout: Int
    /// Current-guard marker (`rv-guard.py`); also the adapter file name.
    let fingerprint: String
    /// Superseded own-command marker, treated as outdated rather than
    /// occupied. Claude-only; nil disables the stale-legacy arm.
    let legacyFingerprint: String?
    /// The host whose hook command asks rv before it starts Python
    /// (`AdapterCommand.renderThroughRv`). Claude-only; nil runs the
    /// adapter for every call.
    var asksRvFirst: HookHost? = nil
}

/// Deep module owning the occupancy-trap merge/inspect policy shared by the
/// Claude and Antigravity hook merges. Per-host enums keep their entry
/// points, inspection/error types, and constants, and delegate here with
/// their `mergeDescriptor`.
///
/// Round-trip, strip/insert/uninstall, and locate still delegate to
/// `HostHooksMergeEngine` via the descriptor's wiring.
enum SettingsMergePolicy {
    enum InspectionState: Equatable, Sendable {
        case absentFile
        case occupied
        /// Current command but missing matchers, or our own superseded
        /// command (Claude stale-legacy). Setup rewrites without `--force`.
        case outdated
        case wired(bakedPath: String)
    }

    /// The single `RV_BINARY=` hook-command construction site. Every path
    /// is shell-quoted when needed (a HOME with a space), since the host
    /// runs the command through a shell. See `AdapterCommand` for the
    /// interpreter and its flags.
    static func hookCommand(rvPath: String, interpreter: String, adapterPath: String) -> String {
        "RV_BINARY=\(ShellWord.quote(rvPath)) "
            + AdapterCommand.render(interpreter: interpreter, adapterPath: adapterPath)
    }

    /// The command this rv writes for `descriptor`'s host.
    static func hookCommand(
        rvPath: String, interpreter: String, adapterPath: String, descriptor: SettingsMergeDescriptor
    ) -> String {
        guard let host = descriptor.asksRvFirst else {
            return hookCommand(rvPath: rvPath, interpreter: interpreter, adapterPath: adapterPath)
        }
        return "RV_BINARY=\(ShellWord.quote(rvPath)) " + AdapterCommand.renderThroughRv(
            rvPath: rvPath, host: host, interpreter: interpreter, adapterPath: adapterPath)
    }

    /// The forms earlier rv releases wrote: the adapter started for every
    /// call (Claude, through 0.3.3), the baked interpreter without
    /// `/usr/bin/env` (0.2.2 on macOS), and before the interpreter was
    /// baked `python3` quoted, and before that unquoted. Still rv's own
    /// command: setup rewrites it without `--force`.
    static func legacyHookCommands(rvPath: String, interpreter: String, adapterPath: String) -> [String] {
        var forms = [
            "RV_BINARY=\(ShellWord.quote(rvPath)) " + AdapterCommand.renderLegacy(adapterPath: adapterPath),
            "RV_BINARY=\(rvPath) \(AdapterCommand.legacyInterpreter) \(adapterPath)",
        ]
        if interpreter.hasPrefix("/") {
            forms.append(hookCommand(rvPath: rvPath, interpreter: interpreter, adapterPath: adapterPath))
            forms.append(
                "RV_BINARY=\(ShellWord.quote(rvPath)) "
                    + AdapterCommand.render(interpreter: interpreter, adapterPath: adapterPath, throughEnv: false)
            )
        }
        return forms
    }

    /// Exclusive adapter location next to the host config file.
    static func adapterPath(configPath: String, descriptor: SettingsMergeDescriptor) -> String {
        PathText.deletingLastComponent(configPath) + "/hooks/" + descriptor.fingerprint
    }

    static func isFingerprinted(command: String, descriptor: SettingsMergeDescriptor) -> Bool {
        command.contains(descriptor.fingerprint)
            || (descriptor.legacyFingerprint.map { command.contains($0) } ?? false)
    }

    /// The rv, interpreter and adapter an `RV_BINARY=` command names: the
    /// current form, or rv's earlier `python3` forms, quoted or unquoted.
    static func parseCommand(_ command: String) -> (rvPath: String, interpreter: String, adapterPath: String)? {
        let envPrefix = "RV_BINARY="
        guard command.hasPrefix(envPrefix) else { return nil }
        if let rv = ShellWord.leadingWord(command.dropFirst(envPrefix.count)),
           rv.rest.hasPrefix(" "),
           let tail = AdapterCommand.parse(rv.rest.dropFirst())
        {
            return (rv.word, tail.interpreter, tail.adapterPath)
        }
        let marker = " \(AdapterCommand.legacyInterpreter) "
        guard let split = command.range(of: marker, options: .backwards) else { return nil }
        let rvStart = command.index(command.startIndex, offsetBy: envPrefix.count)
        guard rvStart <= split.lowerBound else { return nil }
        return (
            String(command[rvStart..<split.lowerBound]),
            AdapterCommand.legacyInterpreter,
            String(command[split.upperBound...])
        )
    }

    static func adapterPath(in command: String) -> String? {
        if let parsed = parseCommand(command) {
            return parsed.adapterPath.hasPrefix("/") ? parsed.adapterPath : nil
        }
        return AdapterCommand.adapterPath(in: command)
    }

    /// The absolute interpreter rv's current command bakes; nil for an
    /// earlier `python3` command or a foreign one.
    static func bakedInterpreter(in command: String) -> String? {
        let envPrefix = "RV_BINARY="
        guard command.hasPrefix(envPrefix),
              let rv = ShellWord.leadingWord(command.dropFirst(envPrefix.count)),
              rv.rest.hasPrefix(" ")
        else { return nil }
        return AdapterCommand.bakedInterpreter(in: rv.rest.dropFirst())
    }

    static func bakedRvPath(in command: String, descriptor: SettingsMergeDescriptor) -> String? {
        if command.hasPrefix("RV_BINARY=") {
            guard let path = parseCommand(command)?.rvPath else { return nil }
            return path.hasPrefix("/") ? path : nil
        }
        guard let legacy = descriptor.legacyFingerprint else { return nil }
        let suffix = " " + legacy
        guard command.hasSuffix(suffix) else { return nil }
        let path = String(command.dropLast(suffix.count))
        guard path.hasPrefix("python3 ") == false, path.contains(" python3 ") == false else {
            return nil
        }
        return path.hasPrefix("/") && path.isEmpty == false ? path : nil
    }

    /// rv's current hook, quoting and timeout included.
    static func matchesCurrentHook(
        _ hook: JSONValue,
        descriptor: SettingsMergeDescriptor
    ) -> Bool {
        ownCommand(hook, descriptor: descriptor, acceptLegacy: false)
            && hook["timeout"]?.int == descriptor.timeout
    }

    /// rv's own command whatever its timeout or quoting. An entry that
    /// differs from the current hook only in its timeout (raised so rvd
    /// always gives up before the host), in path quoting, or in running
    /// `python3` from PATH was written by an older rv: it is outdated, not
    /// a foreign guard, and setup rewrites it without --force.
    static func matchesCurrentCommand(
        _ hook: JSONValue,
        descriptor: SettingsMergeDescriptor
    ) -> Bool {
        ownCommand(hook, descriptor: descriptor, acceptLegacy: true)
    }

    private static func ownCommand(
        _ hook: JSONValue,
        descriptor: SettingsMergeDescriptor,
        acceptLegacy: Bool
    ) -> Bool {
        guard let type = hook["type"]?.string, type == descriptor.hookType,
              let command = hook["command"]?.string,
              let parsed = parseCommand(command),
              parsed.rvPath.hasPrefix("/"),
              parsed.adapterPath.hasPrefix("/"),
              parsed.adapterPath.hasSuffix("/hooks/" + descriptor.fingerprint)
        else {
            return false
        }
        if parsed.interpreter.hasPrefix("/"),
           command == hookCommand(
               rvPath: parsed.rvPath, interpreter: parsed.interpreter, adapterPath: parsed.adapterPath,
               descriptor: descriptor)
        {
            return true
        }
        return acceptLegacy
            && legacyHookCommands(rvPath: parsed.rvPath, interpreter: parsed.interpreter, adapterPath: parsed.adapterPath)
                .contains(command)
    }

    static func isFingerprintedHook(
        _ hook: JSONValue,
        descriptor: SettingsMergeDescriptor
    ) -> Bool {
        HostHooksMergeEngine.isFingerprintedHook(hook, descriptor: descriptor.wiring)
    }

    /// Our own superseded command, not a foreign guard. Hosts without a
    /// legacy marker (Antigravity) never report stale-legacy.
    static func isStaleLegacyHook(
        _ hook: JSONValue,
        descriptor: SettingsMergeDescriptor
    ) -> Bool {
        guard let legacy = descriptor.legacyFingerprint,
              let type = hook["type"]?.string, type == descriptor.hookType,
              let command = hook["command"]?.string
        else {
            return false
        }
        return command.contains(legacy) && command.contains(descriptor.fingerprint) == false
    }

    static func hookEntry(
        rvPath: String,
        interpreter: String,
        adapterPath: String,
        descriptor: SettingsMergeDescriptor
    ) -> HookEntry {
        HookEntry(
            command: hookCommand(
                rvPath: rvPath, interpreter: interpreter, adapterPath: adapterPath, descriptor: descriptor),
            timeout: descriptor.timeout,
            type: descriptor.hookType,
            failClosed: nil,
            statusMessage: nil
        )
    }

    static func rvEntry(
        rvPath: String,
        interpreter: String,
        adapterPath: String,
        matcher: String,
        descriptor: SettingsMergeDescriptor
    ) -> JSONValue {
        .object([
            "matcher": .string(matcher),
            "hooks": .array([
                HostHooksMergeEngine.hookValue(
                    hookEntry(
                        rvPath: rvPath, interpreter: interpreter, adapterPath: adapterPath, descriptor: descriptor)
                ),
            ]),
        ])
    }

    static func hasFileToolMatchers(
        in root: [String: JSONValue],
        descriptor: SettingsMergeDescriptor
    ) -> Bool {
        let present = Set(
            HostHooksMergeEngine.locateFingerprintedHooks(in: root, descriptor: descriptor.wiring)
                .compactMap { $0.matcher }
        )
        return Set(descriptor.fileMatchers).isSubset(of: present)
    }

    /// Returns merged hook-file bytes and whether content changed.
    /// Refuses occupied roots without `force`; outdated roots rewrite.
    static func merge(
        existingData: Data?,
        descriptor: SettingsMergeDescriptor,
        rvPath: String,
        interpreter: String,
        adapterPath: String,
        force: Bool
    ) throws(SettingsMergeError) -> (data: Data, wrote: Bool) {
        do {
            return try HostHooksMergeEngine.merge(
                existingData: existingData,
                descriptor: descriptor.wiring,
                context: HookCommandContext(rvPath: rvPath, interpreter: interpreter, adapterPath: adapterPath),
                willMerge: { root in
                    if force == false, inspectionState(of: root, descriptor: descriptor) == .occupied {
                        throw SettingsMergeError.occupiedWithoutForce
                    }
                }
            )
        } catch let error as SettingsMergeError {
            throw error
        } catch {
            throw SettingsMergeError.unreadable
        }
    }

    /// Strips rv-fingerprinted hooks. Returns `nil` when the file should be removed.
    static func uninstall(
        existingData: Data,
        descriptor: SettingsMergeDescriptor
    ) throws(SettingsMergeError) -> Data? {
        do {
            return try HostHooksMergeEngine.uninstall(
                existingData: existingData,
                descriptor: descriptor.wiring
            )
        } catch {
            throw SettingsMergeError.unreadable
        }
    }

    static func inspectionState(
        of data: Data?,
        descriptor: SettingsMergeDescriptor
    ) -> InspectionState {
        guard let data else { return .absentFile }
        guard let root = try? HostHooksMergeEngine.parseRoot(data) else { return .occupied }
        return inspectionState(of: root, descriptor: descriptor)
    }

    static func inspectionState(
        of root: [String: JSONValue],
        descriptor: SettingsMergeDescriptor
    ) -> InspectionState {
        let located = HostHooksMergeEngine.locateFingerprintedHooks(
            in: root,
            descriptor: descriptor.wiring
        )
        guard located.isEmpty == false else { return .absentFile }

        var allCurrent = true
        var hasStaleLegacy = false
        var hasNonCurrentGuard = false
        for item in located {
            if let itemMatcher = item.matcher,
               descriptor.matchers.contains(itemMatcher),
               matchesCurrentHook(item.hook, descriptor: descriptor)
            {
                continue
            }
            allCurrent = false
            if isStaleLegacyHook(item.hook, descriptor: descriptor)
                || matchesCurrentCommand(item.hook, descriptor: descriptor)
            {
                hasStaleLegacy = true
            } else {
                hasNonCurrentGuard = true
            }
        }

        if allCurrent {
            guard let bakedPath = located.compactMap({
                bakedRvPath(in: $0.hook["command"]?.string ?? "", descriptor: descriptor)
            }).first
            else {
                return .occupied
            }
            let present = Set(located.compactMap { $0.matcher })
            guard Set(descriptor.matchers).isSubset(of: present) else { return .outdated }
            // B4: a host with a session-start list is wired only when that
            // list holds the current adapter too, so doctor sees it missing
            // and setup puts it back.
            if descriptor.wiring.sessionStartListKey != nil,
               HostHooksMergeEngine.locateSessionStartHooks(in: root, descriptor: descriptor.wiring)
                .contains(where: { matchesCurrentHook($0.hook, descriptor: descriptor) }) == false
            {
                return .outdated
            }
            return .wired(bakedPath: bakedPath)
        }
        if hasNonCurrentGuard {
            return .occupied
        }
        if hasStaleLegacy {
            return .outdated
        }
        return .occupied
    }
}

enum SettingsMergeError: Error, Sendable, Equatable {
    case unreadable
    /// `merge` refused occupied hooks without `force`. Per-host merges map
    /// this to their own occupied error; setup surfaces it as
    /// `SetupError.hostHookOccupiedNeedsForce`.
    case occupiedWithoutForce
}
