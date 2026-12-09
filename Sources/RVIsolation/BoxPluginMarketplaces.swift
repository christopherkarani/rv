import Foundation

/// Claude Code plugins in the box (decided 2026-12-09: the user's plugins
/// come along). The box never gets the Mac's plugin cache: its files hold
/// Mac paths, and a plugin's hooks and servers run code. Instead the box's
/// settings declare the marketplaces the user's enabled plugins come from
/// (`extraKnownMarketplaces`), and Claude Code in the box fetches them
/// itself at start, through rv's egress like any download, then loads the
/// enabled plugins (https://code.claude.com/docs/en/plugins/loading). A
/// marketplace added from a folder on the Mac cannot be fetched there and
/// is left out; plugins synced from claude.ai need a claude.ai sign-in,
/// which a held token is not.
enum BoxPluginMarketplaces {
    static let knownPath = ".claude/plugins/known_marketplaces.json"
    /// Plugin id origins that are not marketplaces.
    static let reservedOrigins: Set<String> = ["inline", "skills-dir", "synced"]
    /// Marketplace source kinds the box can fetch over the network.
    static let fetchable: Set<String> = ["github", "git", "url", "git-subdir", "npm"]

    /// Marketplace names behind the plugins `settings` enables.
    static func enabledMarketplaces(_ settings: [String: Any]) -> [String] {
        let enabled = (settings["enabledPlugins"] as? [String: Any]) ?? [:]
        let names = enabled.compactMap { id, value -> String? in
            guard (value as? Bool) == true, let at = id.lastIndex(of: "@") else { return nil }
            let origin = String(id[id.index(after: at)...])
            return origin.isEmpty || reservedOrigins.contains(origin) ? nil : origin
        }
        return Array(Set(names)).sorted()
    }

    /// A marketplace source the box can fetch: a known network kind and no
    /// value that is a path on the Mac.
    static func fetchableSource(_ raw: Any?) -> [String: Any]? {
        guard let source = raw as? [String: Any], let kind = source["source"] as? String, fetchable.contains(kind)
        else { return nil }
        for value in source.values {
            guard let text = value as? String else { return nil }
            if text.hasPrefix("/") || text.hasPrefix("~") || text.hasPrefix("file:") { return nil }
        }
        return source
    }

    /// `settings` with `extraKnownMarketplaces` declaring every enabled
    /// plugin's marketplace the Mac knows and the box can fetch. A
    /// declaration the user already wrote is kept as written.
    static func declare(_ settings: [String: Any], known: Data?) -> [String: Any] {
        let wanted = enabledMarketplaces(settings)
        guard wanted.isEmpty == false,
            let known = known.flatMap({ (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] })
        else { return settings }
        var extra = (settings["extraKnownMarketplaces"] as? [String: Any]) ?? [:]
        for name in wanted where extra[name] == nil {
            guard let entry = known[name] as? [String: Any], let source = fetchableSource(entry["source"]) else { continue }
            extra[name] = ["source": source]
        }
        guard extra.isEmpty == false else { return settings }
        var settings = settings
        settings["extraKnownMarketplaces"] = extra
        return settings
    }
}

extension BoxHomeStagingPlan {
    /// The staged Claude settings with the enabled plugins' marketplaces
    /// declared (``BoxPluginMarketplaces``).
    mutating func declarePluginMarketplaces(known: Data?) {
        let path = ".claude/settings.json"
        guard let index = files.firstIndex(where: { $0.path == path }),
            let settings = (try? JSONSerialization.jsonObject(with: files[index].contents)) as? [String: Any],
            let contents = BoxHomeStaging.json(BoxPluginMarketplaces.declare(settings, known: known))
        else { return }
        files[index] = BoxHomeFile(path: path, contents: contents, rvOwned: files[index].rvOwned)
    }
}
