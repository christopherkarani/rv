import Foundation
import RVDomain
import RVHooks
import RVService

/// The exact hook command rv wrote for each wired agent, read from the
/// agent's own settings through setup's inspection, for a proof call
/// (`HookProver`).
///
/// Command hooks (Claude Code, Codex, Cursor, Antigravity, Grok, Muse) are
/// proved through the command line in the agent's settings file, run as the
/// agent runs it. In-process plugins (Pi, OpenCode, OpenClaw, Hermes) run
/// inside the agent's own runtime, so their proof starts at the
/// `rv hook --host <agent>` call the plugin makes, with the rv path baked
/// into the plugin file.
enum DoctorHookEntrypoints {
    /// One entrypoint per `.wired` host; nil for a wired host whose
    /// command rv cannot find (proved as "couldn't run").
    static func read(
        _ snapshot: HostAdapterInstallationSnapshot, paths: OwnedPaths, fileManager: FileManager
    ) -> [(HookHost, HookEntrypoint?)] {
        HookHost.setupSlotOrder.compactMap { host in
            guard case .wired(_, let data) = snapshot.installation(for: host) else { return nil }
            return (host, entrypoint(host: host, adapter: data, paths: paths, fileManager: fileManager))
        }
    }

    static func entrypoint(
        host: HookHost, adapter: Data, paths: OwnedPaths, fileManager: FileManager
    ) -> HookEntrypoint? {
        let command: String?
        switch host {
        case .claude:
            command = firstCommand(in: adapter) { ClaudeSettingsMerge.matchesCurrentHook($0) }
        case .antigravity:
            command = firstCommand(in: adapter) { AntigravityHooksMerge.matchesCurrentHook($0) }
        case .codex:
            command = fileManager.contents(atPath: paths.codexHooksJSON).flatMap { data in
                firstCommand(in: data) { CodexHooksMerge.matchesCurrentHook($0, adapterPath: paths.codexHook) }
            }
        case .cursor:
            command = fileManager.contents(atPath: paths.cursorHooksJSON).flatMap { data in
                firstCommand(in: data, under: CursorHooksMerge.beforeShellKey) {
                    CursorHooksMerge.matchesCurrentHook($0, adapterPath: paths.cursorHook)
                }
            }
        case .grok, .muse:
            command = firstCommand(in: adapter) { hook in
                hook["command"]?.string?.hasSuffix(" hook --host \(host.rawValue)") == true
            }
        case .pi, .opencode, .openclaw, .hermes:
            // An earlier rv's adapter (setup reads it as wired while its rv
            // runs) is proved through the rv it names, as the agent runs it.
            guard let text = String(data: adapter, encoding: .utf8),
                  let resource = try? HostAdapterResources.load(for: host),
                  let rv = resource.bakedRvPath(in: text) ?? resource.earlierRvPath(in: text),
                  rv.hasPrefix("/"), rv.contains("\\") == false, rv.contains("\"") == false
            else { return nil }
            return HookEntrypoint(host: host, invocation: .argv([rv, "hook", "--host", host.rawValue]))
        }
        return command.map { HookEntrypoint(host: host, invocation: .shell($0)) }
    }

    /// The `command` of the first hook object `matches` accepts, searched
    /// depth first (only under `key` when given).
    static func firstCommand(in data: Data, under key: String? = nil, matches: (JSONValue) -> Bool) -> String? {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        func search(_ value: JSONValue, inside: Bool) -> String? {
            switch value {
            case .object(let object):
                if inside, object["command"]?.string != nil, matches(value) { return object["command"]?.string }
                for name in object.keys.sorted() {
                    if let found = search(object[name] ?? .null, inside: inside || name == key) { return found }
                }
                return nil
            case .array(let items):
                for item in items {
                    if let found = search(item, inside: inside) { return found }
                }
                return nil
            default:
                return nil
            }
        }
        return search(root, inside: key == nil)
    }

    /// Proves every wired host in the live install: rv's own nonce, the
    /// home folder as the call's working directory.
    static func prove(
        _ snapshot: HostAdapterInstallationSnapshot, paths: OwnedPaths, fileManager: FileManager,
        prover: HookProver = HookProver()
    ) async -> [HookProofResult] {
        let found = read(snapshot, paths: paths, fileManager: fileManager)
        let runnable = found.compactMap(\.1)
        let proved = await prover.prove(
            runnable, configDirectory: URL(fileURLWithPath: paths.configDirectory, isDirectory: true),
            cwd: paths.home.rawValue)
        var byHost: [HookHost: HookProofResult] = [:]
        for result in proved { byHost[result.host] = result }
        return found.map { host, _ in
            byHost[host] ?? HookProofResult(host: host, outcome: .couldNotRun, milliseconds: 0)
        }
    }
}
