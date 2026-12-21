import Foundation

/// The rv package that lives inside Pi: `~/.pi/agent/extensions/rv/` with
/// `index.ts`, `package.json` and `rv-context.json`.
///
/// `rv setup` writes it on the Mac (host mode: `rv hook --host pi` on every
/// bash and file tool call). Box staging writes the same two files into the
/// box home with a box `rv-context.json` (the VM is the wall: turn hooks,
/// MCP stand-ins, project trust). Here, below both, so RVCLI and
/// RVIsolation read one copy of the text.
///
/// `rv-context.json` shapes (the package's contract):
/// - host: `{"mode":"host","rvBinary":"/abs/rv"}`
/// - box: `{"mode":"box","wall":"linux|cage","turnHook":"<sh>","startHook":"<sh>",
///   "keys":["Anthropic",…],"mcp":{"<name>":{<Pi mcp.json server entry>}}}`
/// A missing or unreadable context is host mode with the binary baked into
/// `index.ts` (fail closed).
public enum PiPackage {
    /// The rv path placeholder baked into `index.ts`.
    public static let binaryPlaceholder = "__RV_BINARY__"

    /// Home-relative folder Pi loads the package from.
    public static let directoryComponents = [".pi", "agent", "extensions", "rv"]
    public static let indexFileName = "index.ts"
    public static let manifestFileName = "package.json"
    public static let contextFileName = "rv-context.json"

    /// The single-file guard rv wrote before the package
    /// (`~/.pi/agent/extensions/rv-guard.ts`). Setup removes it so Pi does
    /// not load two rv guards.
    public static let legacyGuardComponents = [".pi", "agent", "extensions", "rv-guard.ts"]

    /// Pi's global settings: its `extensions` and `packages` lists can load
    /// or replace extensions, so it is rv wiring like Claude's settings.
    public static let settingsComponents = [".pi", "agent", "settings.json"]

    /// `index.ts` with the placeholder still in it.
    public static var indexTemplate: String {
        String(decoding: PackageResources.rv_pi_index_ts_tmpl, as: UTF8.self)
    }

    /// `package.json`: Pi's manifest naming `./index.ts`.
    public static var manifest: String {
        String(decoding: PackageResources.rv_pi_package_json, as: UTF8.self)
    }

    /// `index.ts` with `rvBinary` baked in as a JS string literal's contents.
    public static func index(rvBinary: String) -> String {
        indexTemplate.replacingOccurrences(of: binaryPlaceholder, with: jsonStringContents(rvBinary))
    }

    /// The host `rv-context.json` that `rv setup` writes next to `index.ts`.
    public static func hostContext(rvBinary: String) -> String {
        "{\"mode\":\"host\",\"rvBinary\":\"\(jsonStringContents(rvBinary))\"}\n"
    }

    /// JSON / JS double-quoted string contents (no quotes); `/` stays bare.
    static func jsonStringContents(_ value: String) -> String {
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
            case "\u{0}"..."\u{1F}", "\u{7F}", "\u{2028}", "\u{2029}":
                out.append("\\u" + scalar.value.paddedDigits(width: 4, radix: 16, uppercase: true))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
