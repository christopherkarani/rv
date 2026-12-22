#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// OpenCode 2's Claude Agent provider in the box: it runs the box's own
/// `claude`, signed in through the login every box on the Mac shares
/// (``BoxClaudeLogin``), so neither rv nor OpenCode holds a Claude
/// credential. OpenCode lists it only after `/connect` (a row in its own
/// database) or when the config names it with its models. rv names it when
/// that shared login exists and the user's config does not already, so a
/// config that picks `claude-agent/opus` (Chris's) starts on it rather than
/// OpenCode's free model. Tested on build 11, 19 Dec 2026: Opus answered with
/// no `/connect`; the full model list arrives from `claude` after the first
/// message.
enum BoxOpenCodeClaudeAgent {
    static let providerID = "claude-agent"
    static let baseModels = ["haiku", "opus", "sonnet"]

    /// Whether Claude left a login file in the shared folder under
    /// `stateRoot` (a regular file, by `lstat` alone; never opened).
    static func hasSharedLogin(stateRoot: String) -> Bool {
        var info = stat()
        let path = "\(BoxClaudeLogin.hostFolder(stateRoot: stateRoot))/\(BoxClaudeLogin.fileName)"
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// `config` (rv's encoded `opencode.json`) with the provider and its
    /// models added; unchanged when it already names the provider or does
    /// not parse.
    static func adding(to config: Data) -> Data {
        guard case .object(var object)? = try? JSONDecoder().decode(JSONValue.self, from: config) else { return config }
        for key in ["providers", "provider"] {
            if case .object(let providers)? = object[key], providers[providerID] != nil { return config }
        }
        var providers: [String: JSONValue] = [:]
        if case .object(let existing)? = object["providers"] { providers = existing }
        var models: [String: JSONValue] = [:]
        for name in Set(baseModels + referenced(in: .object(object))) { models[name] = .object([:]) }
        providers[providerID] = .object(["models": .object(models)])
        object["providers"] = .object(providers)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(JSONValue.object(object))) ?? config
    }

    /// The Claude Agent models the config picks (`model`, `small_model`,
    /// each agent's `model`), without a `#variant`: a plan agent on Fable
    /// then finds its model before `claude` sends the full list.
    static func referenced(in config: JSONValue) -> [String] {
        var picks = [config["model"], config["small_model"]].compactMap { $0?.string }
        for key in ["agent", "agents"] {
            guard case .object(let agents)? = config[key] else { continue }
            picks += agents.values.compactMap { $0["model"]?.string }
        }
        let prefix = providerID + "/"
        return picks.compactMap { pick in
            guard pick.hasPrefix(prefix) else { return nil }
            let name = String(pick.dropFirst(prefix.count).prefix { $0 != "#" })
            return isModelName(name) ? name : nil
        }
    }

    static func isModelName(_ name: String) -> Bool {
        (1...80).contains(name.utf8.count)
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.[]".unicodeScalars.contains($0) }
    }
}
