import Foundation
import RVDomain
import RVHooks

/// Merge / strip the owned OpenCode TUI Ask package in `opencode.json`.
/// Official 1.18.18 file plugins cannot export both `server()` and `tui()`.
/// The globbed `plugins/rv-guard-tui.js` is `{ server() }`. The Ask package
/// exposes only `./tui` so the TUI runtime can paint DialogConfirm.
enum OpenCodeConfigMerge {
    static func merge(existingData: Data?, pluginPath: String) throws -> (data: Data, wrote: Bool) {
        var root = try parseRoot(existingData)
        var plugins = pluginList(from: root)
        if plugins.contains(where: { pluginSpecifier($0) == pluginPath }) {
            let data = encode(root, original: existingData)
            return (data, existingData != data)
        }
        plugins.append(.string(pluginPath))
        root["plugin"] = .array(plugins)
        let data = encode(root, original: existingData)
        return (data, existingData != data)
    }

    static func strip(existingData: Data?, pluginPath: String) throws -> Data? {
        guard let existingData else {
            return nil
        }
        var root = try parseRoot(existingData)
        let plugins = pluginList(from: root).filter { pluginSpecifier($0) != pluginPath }
        if plugins.isEmpty {
            root.removeValue(forKey: "plugin")
        } else {
            root["plugin"] = .array(plugins)
        }
        if root.isEmpty {
            return nil
        }
        return encode(root, original: existingData)
    }

    private static func parseRoot(_ existingData: Data?) throws -> [String: JSONValue] {
        guard let existingData, existingData.isEmpty == false else {
            return [:]
        }
        guard let root = SharedConfigJSON.parseObject(existingData) else {
            throw OpenCodeConfigMergeError.invalidJSON
        }
        return root
    }

    private static func pluginList(from root: [String: JSONValue]) -> [JSONValue] {
        guard let plugin = root["plugin"] else {
            return []
        }
        if let list = plugin.asArray {
            return list
        }
        return [plugin]
    }

    private static func pluginSpecifier(_ plugin: JSONValue) -> String? {
        if let spec = plugin.string {
            return spec
        }
        if let pair = plugin.asArray, let spec = pair.first?.string {
            return spec
        }
        return nil
    }

    private static func encode(_ root: [String: JSONValue], original: Data?) -> Data {
        SharedConfigJSON.encode(root, preservingLayoutOf: original)
    }
}

enum OpenCodeConfigMergeError: Error, Equatable, Sendable {
    case invalidJSON
}

/// OpenCode 2's TUI part on the host: `plugins/rv-tui/` (`HostCompanionWrite.openCodeTuiPart`).
enum OpenCodeTuiPart {
    static let directoryName = "rv-tui"
    static let files = ["index.js", "tui.js", "package.json"]
    /// No `name` / `exports`: OpenCode resolves `index.js` and `tui.js` at
    /// the directory's root (`packages/plugin/src/host.ts`).
    static let packageJSON = "{\n  \"type\": \"module\"\n}\n"

    static func contents() throws -> [(String, String)] {
        [
            ("index.js", try HostAdapterResources.loadOpenCodeTuiServer()),
            ("tui.js", try HostAdapterResources.loadOpenCodeTui()),
            ("package.json", packageJSON),
        ]
    }
}

enum OpenCodeTuiAskPackage {
    static let packageJSON = """
    {
      "name": "rv-guard-tui-ask",
      "type": "module",
      "exports": {
        "./tui": "./tui.js"
      }
    }
    """

    static let tuiJS = """
    import plugin from "../plugins/rv-guard-tui.js";

    export default {
      id: "rv-guard-tui-ask",
      tui: plugin.server,
    };
    """
}
