import Foundation
import RVDomain
import RVHooks
import RVPresentation

/// File-tool door derived from Host adapter bytes and optional companion JSON
/// (the hooks file of an agent whose adapter is a script: Codex, Cursor).
/// Setup writes Claude / Cursor / Grok / Antigravity host JSON only through `apply*`.
enum HostWiring {
    static func fileTools(
        host: HookHost,
        adapterBytes: Data?,
        companionJSON: Data?
    ) -> DoctorFileToolsState {
        switch host {
        case .opencode:
            return .notApplicable
        case .pi, .muse:
            // The rv package guards Pi's read/write/edit/grep/find/ls too,
            // and Muse's hook has no matcher: rv hears every tool.
            return adapterBytes == nil ? .notApplicable : .wired
        case .openclaw, .hermes:
            guard let adapterBytes else {
                return .notApplicable
            }
            // An earlier rv's plugin asks rv about the shell only.
            return isCurrentAdapter(adapterBytes, for: host) ? .wired : .shellOnly
        case .codex:
            guard adapterBytes != nil else {
                return .notApplicable
            }
            guard let companionJSON,
                  let root = jsonObject(companionJSON),
                  CodexHooksMerge.hasFileToolMatcher(in: root)
            else {
                return .shellOnly
            }
            return .wired
        case .claude:
            guard let adapterBytes else {
                return .notApplicable
            }
            guard let root = jsonObject(adapterBytes),
                  ClaudeSettingsMerge.hasFileToolMatchers(in: root)
            else {
                return .shellOnly
            }
            return .wired
        case .antigravity:
            guard let adapterBytes else {
                return .notApplicable
            }
            guard let root = jsonObject(adapterBytes),
                  AntigravityHooksMerge.hasFileToolMatchers(in: root)
            else {
                return .shellOnly
            }
            return .wired
        case .grok:
            guard let adapterBytes else {
                return .notApplicable
            }
            return GrokHookInspect.hasFileToolDoor(in: adapterBytes) ? .wired : .shellOnly
        case .cursor:
            guard adapterBytes != nil else {
                return .notApplicable
            }
            guard let companionJSON,
                  let root = jsonObject(companionJSON),
                  CursorHooksMerge.hasFileToolEntry(in: root)
            else {
                return .shellOnly
            }
            return .wired
        }
    }

    /// Whether Codex's `hooks.json` runs rv for the shell and not for the
    /// file tool.
    static func isCodexShellOnly(_ hooksJSON: Data) -> Bool {
        guard let root = jsonObject(hooksJSON) else { return false }
        return CodexHooksMerge.hasShellMatcher(in: root) && CodexHooksMerge.hasFileToolMatcher(in: root) == false
    }

    /// Merges the Claude settings.json RV slice. `fileTools` is inspect of `data`.
    static func applyClaude(
        existing existingData: Data?,
        rvPath: String,
        interpreter: String,
        adapterPath: String,
        force: Bool = false
    ) throws -> (data: Data, wrote: Bool, fileTools: DoctorFileToolsState) {
        let merged = try ClaudeSettingsMerge.merge(
            existingData: existingData,
            rvPath: rvPath,
            interpreter: interpreter,
            adapterPath: adapterPath,
            force: force
        )
        return (
            data: merged.data,
            wrote: merged.wrote,
            fileTools: fileTools(host: .claude, adapterBytes: merged.data, companionJSON: nil)
        )
    }

    /// Merges the Antigravity hooks.json RV slice. `fileTools` is inspect of `data`.
    static func applyAntigravity(
        existing existingData: Data?,
        rvPath: String,
        interpreter: String,
        adapterPath: String,
        force: Bool = false
    ) throws -> (data: Data, wrote: Bool, fileTools: DoctorFileToolsState) {
        let merged = try AntigravityHooksMerge.merge(
            existingData: existingData,
            rvPath: rvPath,
            interpreter: interpreter,
            adapterPath: adapterPath,
            force: force
        )
        return (
            data: merged.data,
            wrote: merged.wrote,
            fileTools: fileTools(host: .antigravity, adapterBytes: merged.data, companionJSON: nil)
        )
    }

    /// Merges the Cursor hooks.json file-tool slice. `fileTools` is inspect of
    /// the returned companion bytes with the adapter treated as present.
    static func applyCursor(
        existing existingData: Data?,
        interpreter: String,
        adapterPath: String
    ) throws -> (data: Data, wrote: Bool, fileTools: DoctorFileToolsState) {
        let merged = try CursorHooksMerge.merge(
            existingData: existingData,
            interpreter: interpreter,
            adapterPath: adapterPath
        )
        return (
            data: merged.data,
            wrote: merged.wrote,
            fileTools: fileTools(
                host: .cursor,
                adapterBytes: merged.data,
                companionJSON: merged.data
            )
        )
    }

    /// Exclusive Grok `rv.json` document. `fileTools` is inspect of `data`.
    static func applyGrok(
        existing existingData: Data?,
        rendered: Data
    ) -> (data: Data, wrote: Bool, fileTools: DoctorFileToolsState) {
        let merged = GrokHookInspect.merge(existingData: existingData, rendered: rendered)
        return (
            data: merged.data,
            wrote: merged.wrote,
            fileTools: fileTools(host: .grok, adapterBytes: merged.data, companionJSON: nil)
        )
    }

    private static func isCurrentAdapter(_ data: Data, for host: HookHost) -> Bool {
        guard let text = String(data: data, encoding: .utf8),
              let adapter = try? HostAdapterResources.load(for: host)
        else { return false }
        return adapter.matchesCurrent(text)
    }

    private static func jsonObject(_ data: Data) -> [String: JSONValue]? {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return nil
        }
        return value.asObject
    }
}
