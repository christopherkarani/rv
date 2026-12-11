import Foundation

/// One host entry rv rewrites, as the person sees it before saying yes:
/// the entry before and after, each one line of JSON with every
/// environment and header value masked and credential-like arguments and
/// URLs redacted. No secret value is ever in this text.
public struct MCPRouteChange: Sendable, Equatable {
    public var host: MCPHost
    public var path: String
    public var name: String
    public var before: String
    public var after: String
}

extension MCPAdoption {
    /// What `rv mcp remove` puts back: each entry rv wrote that is still as
    /// rv wrote it, from the setup manifest `records`. Entries changed
    /// since are left alone by undo, and are not listed here.
    public static func undoPreview(
        records: [MCPSetupRecord], host: MCPHost?,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> [MCPRouteChange] {
        var roots: [String: JSONValue?] = [:]
        var changes: [MCPRouteChange] = []
        for record in records where host == nil || record.host == host?.rawValue {
            guard let recordHost = MCPHost(rawValue: record.host) else { continue }
            if record.keyPath == MCPCodexRewrite.recordKeyPath {
                guard case .data(let bytes) = read(URL(fileURLWithPath: record.configPath)),
                    let written = record.written["text"]?.stringValue,
                    String(decoding: bytes, as: UTF8.self).components(separatedBy: written).count == 2
                else { continue }
                changes.append(MCPRouteChange(
                    host: recordHost, path: record.configPath, name: record.name,
                    before: rvEntry(record.name, record.written["entry"] ?? .object(JSONObject())),
                    after: shownEntry(record.name, record.original["entry"] ?? .object(JSONObject()))))
                continue
            }
            if roots[record.configPath] == nil {
                let url = URL(fileURLWithPath: record.configPath)
                if case .data(let bytes) = read(url) {
                    roots[record.configPath] = try? JSONValue.parse(bytes, maximumDepth: 128)
                } else {
                    roots[record.configPath] = .some(nil)
                }
            }
            guard let root = roots[record.configPath] ?? nil,
                (MCPHostSetup.value(at: record.keyPath + [record.name], in: root) ?? .null) == record.written
            else { continue }
            changes.append(MCPRouteChange(
                host: recordHost, path: record.configPath, name: record.name,
                before: rvEntry(record.name, record.written), after: shownEntry(record.name, record.original)))
        }
        return changes
    }

    /// The manifest `rv mcp setup` and `rv mcp add` keep in `configDirectory`.
    public static func setupRecords(configDirectory: URL) -> [MCPSetupRecord] {
        MCPHostSetup.loadManifest(configDirectory)
    }

    /// `"name": {…}` on one line, with no secret value in it.
    public static func shownEntry(_ name: String, _ entry: JSONValue) -> String {
        guard entry != .null else { return absent(name) }
        return MCPDisplayedText.field(JSONValue.string(name).compactText + ": " + masked(entry).compactText)
    }

    /// The gateway entry rv writes, exactly: rv's path, `mcp serve` and the
    /// server name hold nothing secret.
    static func rvEntry(_ name: String, _ entry: JSONValue) -> String {
        guard entry != .null else { return absent(name) }
        return MCPDisplayedText.field(JSONValue.string(name).compactText + ": " + entry.compactText)
    }

    /// No entry by this name: rv's one entry before it was added, or an
    /// app's own entry once rv serves it.
    static func absent(_ name: String) -> String {
        MCPDisplayedText.field(JSONValue.string(name).compactText + ": (none)")
    }

    /// Entry keys whose values hosts use for plain settings. Any other
    /// key's strings are masked whole.
    static let plainKeys: Set<String> = [
        "type", "transport", "mode", "description", "cwd", "enabled", "disabled", "timeout", "trust",
        "alwaysAllow", "autoApprove", "includeTools", "excludeTools",
    ]

    /// `entry` with every value that could be a credential replaced:
    /// environment and header values always, arguments and URLs through
    /// `MCPRedaction`, and any other string that looks like a token or
    /// names a secret inline (`token=…`). Args or a command that are not
    /// all text are masked whole: the flag rule needs the words in order.
    static func masked(_ entry: JSONValue) -> JSONValue {
        guard case .object(let object) = entry else { return maskedValues(entry) }
        var shown = JSONObject()
        // A string command and text args are masked as one list of words,
        // so a flag in one and its value in the other is still caught.
        let line: MCPCommandLine.Masked? = object["command"]?.stringValue.flatMap { command in
            switch object["args"] {
            case nil: MCPCommandLine.masked(command: command, args: [])
            case let args?: args.stringArray.map { MCPCommandLine.masked(command: command, args: $0) }
            }
        }
        for (key, value) in object.entries {
            switch key {
            case "command" where line != nil, "args" where line != nil:
                guard let line else { continue }
                shown[key] = key == "command" ? .string(line.command) : .array(line.args.map(JSONValue.string))
            case "env", "environment", "headers", "http_headers":
                shown[key] = maskedValues(value)
            case "args":
                shown[key] = value.stringArray.map { .array(MCPCommandLine.masked(command: "", args: $0).args.map(JSONValue.string)) }
                    ?? maskedValues(value)
            case "command":
                if let words = value.stringArray, words.isEmpty == false {
                    shown[key] = .array(maskedCommand(words).map(JSONValue.string))
                } else if let line = value.stringValue {
                    let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
                    shown[key] = .string(maskedCommand(words).joined(separator: " "))
                } else {
                    shown[key] = maskedValues(value)
                }
            case "description":
                // Free text: a secret's name followed by more words may be
                // followed by its value (`my token is X`), so it is hidden.
                shown[key] = value.stringValue.map { text in
                    .string(namesASecretBeforeMoreWords(text) ? MCPRedaction.mask : maskedWord(text))
                } ?? maskedValues(value)
            case "url", "httpUrl", "serverUrl":
                shown[key] = value.stringValue.map { .string(MCPRedaction.url($0).display) } ?? maskedLeaves(value)
            default:
                shown[key] = plainKeys.contains(key) ? maskedLeaves(value) : maskedValues(value)
            }
        }
        return .object(shown)
    }

    /// A command line's words: the program masked if it looks secret, the
    /// rest through the flag rule (`--token X`, `--api-key=X`).
    static func maskedCommand(_ words: [String]) -> [String] {
        guard let first = words.first else { return [] }
        return [maskedWord(first)] + MCPCommandLine.masked(command: "", args: Array(words.dropFirst())).args
    }

    static func maskedWord(_ word: String) -> String {
        textCarriesSecret(word) ? MCPRedaction.mask : word
    }

    static func namesASecretBeforeMoreWords(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ":=,.;\"'")) }
        return words.dropLast().contains { $0.isEmpty == false && MCPRedaction.isSecretName($0) }
    }

    /// A token, a secret-carrying path or URL, or a secret named inline,
    /// in the text or in any piece of it (`/srv/token=x`, `a password=x`).
    static func textCarriesSecret(_ text: String) -> Bool {
        func carries(_ piece: String) -> Bool {
            MCPRedaction.looksLikeToken(piece) || MCPRedaction.valueCarriesSecret(piece)
                || MCPRedaction.namedValueCarriesSecret(piece)
        }
        if carries(text) { return true }
        return text.split(whereSeparator: { $0.isWhitespace || "/?&;,#".contains($0) }).contains { carries(String($0)) }
    }

    /// Every string inside `value` masked: names stay, values never show.
    static func maskedValues(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object):
            var shown = JSONObject()
            for (key, item) in object.entries { shown[key] = maskedValues(item) }
            return .object(shown)
        case .array(let items): return .array(items.map(maskedValues))
        case .string: return .string(MCPRedaction.mask)
        case .null, .bool, .number: return value
        }
    }

    static func maskedLeaves(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object):
            var shown = JSONObject()
            for (key, item) in object.entries {
                shown[key] = MCPRedaction.isSecretName(key) ? maskedValues(item) : maskedLeaves(item)
            }
            return .object(shown)
        case .array(let items): return .array(items.map(maskedLeaves))
        case .string(let text):
            if text.contains("://") { return .string(MCPRedaction.url(text).display) }
            return .string(maskedWord(text))
        case .null, .bool, .number: return value
        }
    }
}

extension MCPHost {
    /// The host's name as a person knows it.
    public var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .claudeDesktop: "Claude Desktop"
        case .cursor: "Cursor"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .gemini: "Gemini"
        case .antigravity: "Antigravity"
        case .vscode: "VS Code"
        case .windsurf: "Windsurf"
        case .muse: "Muse"
        }
    }

    /// The host a person typed: its raw value (`claude-code`, `cursor`),
    /// or `claude` for Claude Code, as the MCP gateway page spells it.
    public init?(word: String) {
        let folded = word.lowercased()
        if folded == "claude" {
            self = .claudeCode
        } else if let host = MCPHost(rawValue: folded) {
            self = host
        } else {
            return nil
        }
    }
}
