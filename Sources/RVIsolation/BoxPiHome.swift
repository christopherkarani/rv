import Foundation
import RVDomain

/// Pi in rv's box (`rv pi`): the files rv lays over the box home every
/// launch. Pure; `BoxAgentLaunchPlan.plan` calls it with the lease's
/// placeholders and gateway URLs only, never a real key.
///
/// - `~/.pi/agent/models.json`: the user's own (keys dropped) with
///   `providers.<piId>.baseUrl` set to rv's gateway for every key the box
///   holds a placeholder for. The placeholder itself is in Pi's own
///   variable (`ANTHROPIC_API_KEY`, ...), which the lease sets.
/// - `~/.pi/agent/settings.json`: the user's own with a quiet start and a
///   `pi update` that says rv updates Pi with its image (Pi is pinned there).
/// - `~/.pi/agent/extensions/rv/`: rv's package (`index.ts`,
///   `package.json`) and `rv-context.json`, which puts it in box mode.
///
/// The Pi process also starts with `--offline` (``BoxAgentMode``): Pi sets
/// `PI_OFFLINE=1` and `PI_SKIP_VERSION_CHECK=1` from it, so no start-up
/// call to pi.dev ever reaches rv's egress.
package enum BoxPiHome {
    package static let agentDirectory = ".pi/agent"
    package static let modelsPath = ".pi/agent/models.json"
    package static let settingsPath = ".pi/agent/settings.json"
    package static let mcpPath = ".pi/agent/mcp.json"
    package static let packageFolder = ".pi/agent/extensions/rv"
    package static let indexPath = packageFolder + "/index.ts"
    package static let manifestPath = packageFolder + "/package.json"
    package static let contextPath = packageFolder + "/rv-context.json"

    /// The rv path baked into the box's copy of the package: a path that
    /// exists in no guest and no Mac, so the cage (which runs on the Mac)
    /// never finds a real rv there. The package honours box mode only when
    /// its baked rv is absent; a package that cannot read `rv-context.json`
    /// falls back to host mode on a missing binary, which stops every tool
    /// call (fail closed).
    package static let boxRvPath = "/nonexistent/rv-box/rv"

    /// What `pi update` runs in the box: one line, and a failing exit.
    package static let selfUpdateCommand = [
        "/bin/sh", "-c",
        "echo 'Pi in this box is pinned by rv'\\''s agent image; a newer rv brings a newer Pi.' >&2; exit 1",
    ]

    /// The package manifest (Pi's `pi.extensions` form).
    package static var manifest: String { PiPackage.manifest }

    /// rv's package source for the box (``PiPackage``, the same text
    /// `rv setup` writes on the Mac) with the guest's missing rv path baked in.
    package static func packageSource() -> String? {
        PiPackage.index(rvBinary: boxRvPath)
    }

    /// One provider the launch routes: Pi's id, the placeholder's variable
    /// and the base URL Pi gets.
    package struct Staged: Sendable, Equatable {
        package let provider: PiProvider
        package let baseURL: String
    }

    /// The providers the lease holds a placeholder and a gateway URL for,
    /// among those the catalog routes. `lease` must already be filtered to
    /// placeholders and gateway URLs (`BoxAgentLaunchStaging`).
    package static func staged(lease: [String: String], routes: [PiProviders.Route]) -> [Staged] {
        routes.compactMap { route in
            let variable = route.provider.variable
            guard lease[variable] != nil, let gateway = gatewayURL(lease: lease, secret: variable) else { return nil }
            return Staged(provider: route.provider, baseURL: gateway + route.suffix)
        }
    }

    /// The lease's gateway URL for `secret`: `http://127.0.0.1:<port>/s/<secret>`.
    static func gatewayURL(lease: [String: String], secret: String) -> String? {
        lease.values.sorted().first { value in
            value.hasPrefix("http://127.0.0.1:") && value.hasSuffix("/s/\(secret)")
                && Int(value.dropFirst("http://127.0.0.1:".count).prefix { $0 != "/" }) != nil
        }
    }

    /// Everything rv lays over the Pi home for one launch.
    package struct Input: Sendable {
        package var staged: [Staged]
        /// `linux` (the micro-VM) or `cage`.
        package var wall: String
        package var bridge: BoxMCPBridge.Endpoint?
        package var packageSource: String?

        package init(staged: [Staged], wall: String, bridge: BoxMCPBridge.Endpoint?, packageSource: String?) {
            self.staged = staged
            self.wall = wall
            self.bridge = bridge
            self.packageSource = packageSource
        }
    }

    static func files(_ input: Input, over home: BoxHomeStagingPlan) -> [BoxHomeFile] {
        func object(_ path: String) -> [String: Any] {
            home.file(path).flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] } ?? [:]
        }
        var files: [BoxHomeFile] = []
        if let data = BoxHomeStaging.json(models(object(modelsPath), staged: input.staged)) {
            files.append(BoxHomeFile(path: modelsPath, contents: data))
        }
        if let data = BoxHomeStaging.json(settings(object(settingsPath))) {
            files.append(BoxHomeFile(path: settingsPath, contents: data))
        }
        if let source = input.packageSource {
            files.append(BoxHomeFile(path: indexPath, contents: Data(source.utf8)))
            files.append(BoxHomeFile(path: manifestPath, contents: Data(manifest.utf8)))
        }
        if let data = BoxHomeStaging.json(context(wall: input.wall, staged: input.staged, bridge: input.bridge)) {
            files.append(BoxHomeFile(path: contextPath, contents: data))
        }
        return files
    }

    /// The user's `models.json` with each routed provider's `baseUrl` set
    /// to the gateway. Fields there that would carry or replace the key
    /// (`apiKey`, `authHeader`, `oauth`) go: models.json's `apiKey` beats
    /// Pi's variable, and the variable holds the placeholder.
    static func models(_ user: [String: Any], staged: [Staged]) -> [String: Any] {
        var object = user
        var providers = object["providers"] as? [String: Any] ?? [:]
        for entry in staged {
            var provider = providers[entry.provider.piID] as? [String: Any] ?? [:]
            for key in ["apiKey", "authHeader", "oauth"] { provider[key] = nil }
            provider["baseUrl"] = entry.baseURL
            providers[entry.provider.piID] = provider
        }
        object["providers"] = providers
        return object
    }

    /// The user's `settings.json` with rv's quiet start and `pi update`.
    /// The Mac's `lastChangelogVersion` goes: it names the Mac's Pi, and
    /// against the image's newer one Pi printed every changelog entry
    /// since, on every start (this file is laid over every launch). With
    /// none, Pi takes the start as a fresh install and prints nothing.
    /// The Radius intro counts as seen: the box's keys come from rv.
    static func settings(_ user: [String: Any]) -> [String: Any] {
        var object = user
        object["lastChangelogVersion"] = nil
        object["radiusIntroShown"] = true
        object["quietStartup"] = "header"
        object["selfUpdateCommand"] = selfUpdateCommand
        return object
    }

    /// `rv-context.json` (the contract with rv's package): box mode, the
    /// wall, the turn hooks, the keys staged and the MCP stand-ins as Pi
    /// `mcp.json` server entries.
    static func context(wall: String, staged: [Staged], bridge: BoxMCPBridge.Endpoint?) -> [String: Any] {
        var mcp: [String: Any] = [:]
        if let bridge {
            // Pi's server names: letters, digits, `_` and `-` only.
            for name in bridge.servers where BoxMCPBridge.isServerName(name) && name.contains(".") == false {
                mcp[name] = BoxMCPBridge.standIn(name, bridge)
            }
        }
        return [
            "mode": "box",
            "wall": wall,
            "turnHook": BoxTurnVerb.hookCommand,
            "startHook": BoxTurnVerb.startHookCommand,
            "keys": PiProviders.displayNames(staged.map(\.provider)),
            "mcp": mcp,
        ]
    }
}
