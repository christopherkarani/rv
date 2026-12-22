import Foundation
import RVDomain

/// Failure when an embedded Host adapter resource cannot be decoded.
package enum HostAdapterResourceError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingTemplate(HookHost)

    package var description: String {
        switch self {
        case .missingTemplate(let host):
            return "missing Host adapter template for \(host.rawValue)"
        }
    }
}

/// An embedded Host adapter template for one `HookHost`.
package struct HostAdapterResource: Sendable {
    private let template: String

    fileprivate init(template: String) {
        self.template = template
    }

    /// Returns the adapter source with the rv-binary placeholder replaced by `rvPath`.
    package func rendered(rvPath: String) -> String {
        template.replacingOccurrences(
            of: HostAdapterResources.rvPlaceholder,
            with: HostAdapterString.escape(rvPath)
        )
    }

    /// Returns the rv path baked into `existing`, or `nil` when it is not this adapter.
    package func bakedRvPath(in existing: String) -> String? {
        let parts = template.components(separatedBy: HostAdapterResources.rvPlaceholder)
        guard parts.count > 1 else { return existing == template ? "" : nil }
        let prefix = parts[0]
        guard existing.hasPrefix(prefix) else { return nil }
        let afterPrefix = existing.dropFirst(prefix.count)
        let second = parts[1]
        let substitution: String
        if second.isEmpty {
            substitution = String(afterPrefix)
        } else {
            guard let range = afterPrefix.range(of: second) else { return nil }
            substitution = String(afterPrefix[..<range.lowerBound])
        }
        guard parts.joined(separator: substitution) == existing else { return nil }
        return HostAdapterString.unescape(substitution)
    }

    /// The rv path in an adapter an earlier rv wrote, or nil: `existing`
    /// carries this template's own rv-binary line (`const RV_BINARY =
    /// "…";`) with a path in it, but the rest no longer matches. Setup
    /// then rewrites the file as rv's own instead of calling it another
    /// tool's (18 Dec: every template change left Pi and OpenCode
    /// unguarded after an upgrade).
    package func earlierRvPath(in existing: String) -> String? {
        guard let line = template.split(separator: "\n", omittingEmptySubsequences: false)
            .first(where: { $0.contains(HostAdapterResources.rvPlaceholder) })
        else { return nil }
        let parts = line.components(separatedBy: HostAdapterResources.rvPlaceholder)
        guard parts.count == 2, parts[0].isEmpty == false, parts[1].isEmpty == false else { return nil }
        for candidate in existing.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(candidate)
            guard text.hasPrefix(parts[0]), text.hasSuffix(parts[1]),
                  text.count > parts[0].count + parts[1].count
            else { continue }
            let path = String(text.dropFirst(parts[0].count).dropLast(parts[1].count))
            guard path.isEmpty == false, path.contains("\"") == false else { continue }
            return HostAdapterString.unescape(path)
        }
        return nil
    }

    /// True when `existing` is this adapter with any single baked rv path.
    package func matchesCurrent(_ existing: String) -> Bool {
        bakedRvPath(in: existing) != nil
    }
}

/// Escapes filesystem paths as JSON / JS double-quoted string *contents*
/// (no surrounding quotes). Shared by Grok JSON and Pi/OpenCode literals.
enum HostAdapterString {
    static func escape(_ value: String) -> String {
        if let data = try? JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed]
        ),
            let encoded = String(data: data, encoding: .utf8),
            encoded.count >= 2,
            encoded.first == "\"",
            encoded.last == "\""
        {
            // Foundation may emit `\/`; JSON and JS both treat `/` as unescaped.
            // Keep ordinary paths byte-identical to pre-escape installs.
            return String(encoded.dropFirst().dropLast())
                .replacingOccurrences(of: "\\/", with: "/")
        }
        // Total fallback if Foundation ever refuses a String: minimal JSON
        // string-content escaping. Same contract (`/` stays bare).
        return manualEscape(value)
    }

    // Internal (not private) so RVHooksTests pins it directly. Non-short
    // escapes intentionally diverge from Foundation: uppercase `\u00XX`
    // hex here vs Foundation's lowercase, and U+007F escaped here vs raw
    // there. Both spellings decode identically, so the divergence is
    // accepted; do not "fix" it into an escape()-coupled tautology.
    static func manualEscape(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"":
                out.append("\\\"")
            case "\\":
                out.append("\\\\")
            case "\n":
                out.append("\\n")
            case "\r":
                out.append("\\r")
            case "\t":
                out.append("\\t")
            case "\u{8}":
                out.append("\\b")
            case "\u{C}":
                out.append("\\f")
            case "\u{0}"..."\u{1F}", "\u{7F}":
                out.append(String(format: "\\u%04X", scalar.value))
            default:
                out.append(Character(scalar))
            }
        }
        return out
    }

    static func unescape(_ value: String) -> String? {
        var quoted = "\""
        quoted.append(value)
        quoted.append("\"")
        guard let data = quoted.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(
                  with: data,
                  options: [.fragmentsAllowed]
              ) as? String
        else {
            return nil
        }
        return decoded
    }
}

/// Embedded Host adapter templates for the supported hosts.
package enum HostAdapterResources {
    fileprivate static let rvPlaceholder = "__RV_BINARY__"

    /// Returns the embedded adapter resource for `host`.
    ///
    /// - Throws: `HostAdapterResourceError.missingTemplate` when the resource is
    ///   missing, empty, or lacks the placeholder.
    package static func load(
        for host: HookHost
    ) throws(HostAdapterResourceError) -> HostAdapterResource {
        let bytes: [UInt8]
        switch host {
        case .grok:
            bytes = PackageResources.rv_json_tmpl
        case .pi:
            // The rv package's index.ts lives in RVDomain (`PiPackage`) so
            // box staging reads the same text.
            bytes = Array(PiPackage.indexTemplate.utf8)
        case .opencode:
            bytes = PackageResources.rv_guard_js_tmpl
        case .openclaw:
            bytes = PackageResources.rv_guard_openclaw_js_tmpl
        case .hermes:
            bytes = PackageResources.rv_guard_hermes_py_tmpl
        case .codex:
            bytes = PackageResources.rv_guard_codex_py_tmpl
        case .cursor:
            bytes = PackageResources.rv_guard_cursor_py_tmpl
        case .claude:
            bytes = PackageResources.rv_guard_claude_py_tmpl
        case .antigravity:
            bytes = PackageResources.rv_guard_antigravity_py_tmpl
        case .muse:
            bytes = PackageResources.rv_hooks_muse_json_tmpl
        }
        guard let text = String(bytes: bytes, encoding: .utf8),
              text.isEmpty == false,
              text.contains(rvPlaceholder)
        else {
            throw HostAdapterResourceError.missingTemplate(host)
        }
        return HostAdapterResource(template: text)
    }

    /// Returns the OpenClaw plugin manifest or Hermes `plugin.yaml`.
    package static func loadPluginManifest(
        for host: HookHost
    ) throws(HostAdapterResourceError) -> String {
        switch host {
        case .openclaw:
            return try loadCompanion(PackageResources.openclaw_plugin_json, host: host)
        case .hermes:
            return try loadCompanion(PackageResources.hermes_plugin_yaml, host: host)
        case .grok, .pi, .opencode, .claude, .codex, .cursor, .antigravity, .muse:
            throw HostAdapterResourceError.missingTemplate(host)
        }
    }

    /// Returns the OpenClaw or Pi package manifest (`package.json`).
    package static func loadPackageManifest(
        for host: HookHost
    ) throws(HostAdapterResourceError) -> String {
        switch host {
        case .openclaw:
            return try loadCompanion(PackageResources.openclaw_package_json, host: host)
        case .pi:
            return try loadCompanion(Array(PiPackage.manifest.utf8), host: host)
        case .grok, .opencode, .claude, .hermes, .codex, .cursor, .antigravity, .muse:
            throw HostAdapterResourceError.missingTemplate(host)
        }
    }

    /// Returns the OpenCode TUI Ask companion (`rv-guard-tui.js`).
    package static func loadOpenCodeTuiPlugin() throws(HostAdapterResourceError) -> String {
        try loadCompanion(PackageResources.rv_guard_tui_js, host: .opencode)
    }

    /// rv's OpenCode 2 TUI part (`tui.js`): the rv panel, footer, `/rv`
    /// and stop toasts, reading the server part's state over the plugin
    /// RPC `rv`. OpenCode finds it beside a plugin directory's server part
    /// (`packages/plugin/src/host.ts`, the `tui` entry).
    package static func loadOpenCodeTui() throws(HostAdapterResourceError) -> String {
        try loadCompanion(PackageResources.rv_tui_js, host: .opencode)
    }

    /// The host's `plugins/rv-tui/index.js`: a server part that does
    /// nothing, so OpenCode 2 lists the directory as a plugin and loads its
    /// `tui.js`. The guard itself stays `plugins/rv-guard.js`.
    package static func loadOpenCodeTuiServer() throws(HostAdapterResourceError) -> String {
        try loadCompanion(PackageResources.rv_tui_server_js, host: .opencode)
    }

    private static func loadCompanion(
        _ bytes: [UInt8],
        host: HookHost
    ) throws(HostAdapterResourceError) -> String {
        guard let text = String(bytes: bytes, encoding: .utf8),
              text.isEmpty == false
        else {
            throw HostAdapterResourceError.missingTemplate(host)
        }
        return text
    }
}

/// rv's code review script for boxes (`rv review`): the bytes rv installs
/// into the micro-VM's read-only tools share, where box Claude's Stop and
/// SessionStart hooks run it. Not a template: it names no rv binary.
package enum BoxReviewScript {
    package static var bytes: [UInt8] { PackageResources.rv_review_py }
}
