import Foundation
import enum RVDomain.PathText

/// Server setup text a person copied from a README, a site or another
/// app: read as data, never run. `rv mcp add` takes any of
///
/// - a config file's JSON, whole or a piece (`mcpServers`, VS Code's
///   `servers`, OpenCode's `mcp`, one bare server),
/// - Codex's TOML (`[mcp_servers.name]`),
/// - another app's install command (`claude mcp add …`, `codex mcp add …`,
///   `gemini mcp add …`, `claude mcp add-json …`),
/// - the command that starts a server (`npx -y some-mcp`), and
/// - a server's address (`https://mcp.notion.com/mcp`).
public enum MCPCopied {
    public static let maximumBytes = 64 * 1024
    /// Servers one copy may bring.
    static let maximumServers = 16

    public enum Refusal: Error, Sendable, Equatable {
        /// Nothing in it says how to run a server.
        case noServer
        /// A server setup rv cannot use, and why.
        case unusable(String)
    }

    public static func read(_ text: String) -> Result<[MCPHostEntry], Refusal> {
        guard text.utf8.count <= maximumBytes else { return .failure(.noServer) }
        let text = unfenced(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard text.isEmpty == false else { return .failure(.noServer) }
        let found: [MCPHostEntry]
        if text.hasPrefix("{") || text.hasPrefix("\"") || text.hasPrefix("//") {
            found = json(text)
        } else if text.contains("[mcp_servers.") {
            found = toml(text)
        } else {
            switch command(text) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let entry): found = [entry]
            }
        }
        guard found.isEmpty == false else { return .failure(.noServer) }
        guard found.count <= maximumServers else { return .failure(.unusable("that is more than \(maximumServers) servers at once")) }
        for entry in found {
            guard isName(entry.name) else {
                return .failure(.unusable("\(MCPDisplayedText.field(entry.name)) isn't a name rv can use"))
            }
            if entry.unreadable != nil { return .failure(.unusable("\(entry.name)'s arguments aren't text")) }
        }
        return .success(found)
    }

    /// Text inside a copied ``` fence, and a shell prompt taken off.
    static func unfenced(_ text: String) -> String {
        guard text.hasPrefix("```") else { return text }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeFirst()
        if let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) {
            lines = Array(lines[..<end])
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Config files

    /// The app the pieces are read as; its file is never touched.
    private static let file = MCPHostFile(
        host: .cursor, scope: .user, path: URL(fileURLWithPath: "/copied"), format: .json(keyPath: ["mcpServers"], lenient: true, opencode: false))
    private static let openCodeFile = MCPHostFile(
        host: .opencode, scope: .user, path: URL(fileURLWithPath: "/copied"), format: .json(keyPath: ["mcp"], lenient: true, opencode: true))
    private static let codexFile = MCPHostFile(
        host: .codex, scope: .user, path: URL(fileURLWithPath: "/copied"), format: .codexTOML)

    private static func json(_ text: String) -> [MCPHostEntry] {
        func parse(_ text: String) -> JSONObject? {
            (try? JSONValue.parse(Data(text.utf8), maximumDepth: 32, lenient: true))?.objectValue
        }
        // READMEs often print a piece: `"mcpServers": { … }` with no braces around.
        var piece = text
        while piece.hasSuffix(",") { piece.removeLast() }
        guard let root = parse(text) ?? parse("{\(piece)}") else { return [] }
        if let mcp = root["mcp"]?.objectValue, mcp["servers"] == nil, mcp.entries.contains(where: { $0.value["command"]?.arrayValue != nil }) {
            return mcp.entries.compactMap { name, value in
                value.objectValue.flatMap { MCPInventory.opencodeEntry(name: name, object: $0, file: openCodeFile) }
            }
        }
        for list in [root["mcpServers"], root["mcp"]?["servers"], root["servers"], root["mcp"], root["context_servers"]] {
            if let servers = list?.objectValue { return entries(servers) }
        }
        // One server with no name around it: named after what it runs.
        if let entry = MCPInventory.standardEntry(name: "", object: root, file: file) {
            var entry = entry
            entry.name = root["name"]?.stringValue ?? name(for: entry.transport)
            return [entry]
        }
        return entries(root)
    }

    private static func entries(_ servers: JSONObject) -> [MCPHostEntry] {
        servers.entries.compactMap { name, value in
            value.objectValue.flatMap { MCPInventory.standardEntry(name: name, object: $0, file: file) }
        }
    }

    private static func toml(_ text: String) -> [MCPHostEntry] {
        guard case .success(let entries) = MCPInventory.entries(in: Data(text.utf8), file: codexFile) else { return [] }
        return entries.map { entry in
            var entry = entry
            entry.host = .cursor
            return entry
        }
    }

    // MARK: Commands

    private static func command(_ text: String) -> Result<MCPHostEntry, Refusal> {
        guard var words = words(text), words.isEmpty == false else { return .failure(.noServer) }
        if words[0] == "$" || words[0] == "%" { words.removeFirst() }
        guard let first = words.first else { return .failure(.noServer) }
        if words.count == 1, let entry = address(first, name: nil) { return .success(entry) }
        let program = PathText.lastComponent(first)
        if ["claude", "codex", "gemini"].contains(program), words.count > 3, words[1] == "mcp" {
            switch words[2] {
            case "add-json": return addJSON(Array(words.dropFirst(3)))
            case "add": return add(Array(words.dropFirst(3)))
            default: return .failure(.noServer)
            }
        }
        // The command a server is started with. Only package runners and
        // docker: any other copied line is not taken for a server.
        guard ["npx", "bunx", "uvx", "pnpx", "docker", "pipx", "deno"].contains(program), words.count > 1 else {
            return .failure(.noServer)
        }
        let transport = MCPTransport.stdio(command: first, args: Array(words.dropFirst()))
        return .success(entry(name(for: transport), transport))
    }

    /// `claude mcp add-json name '{…}'`.
    private static func addJSON(_ words: [String]) -> Result<MCPHostEntry, Refusal> {
        let plain = withoutScope(words)
        guard plain.count == 2, let object = (try? JSONValue.parse(Data(plain[1].utf8), maximumDepth: 32, lenient: true))?.objectValue,
            let entry = MCPInventory.standardEntry(name: plain[0], object: object, file: file)
        else { return .failure(.noServer) }
        return .success(entry)
    }

    private static func withoutScope(_ words: [String]) -> [String] {
        var plain: [String] = []
        var index = 0
        while index < words.count {
            if words[index] == "-s" || words[index] == "--scope" { index += 2; continue }
            if words[index].hasPrefix("--scope=") == false { plain.append(words[index]) }
            index += 1
        }
        return plain
    }

    /// The words after `<app> mcp add`: flags anywhere before `--`, a name,
    /// then an address or the command.
    private static func add(_ words: [String]) -> Result<MCPHostEntry, Refusal> {
        var plain: [String] = []
        var environment: [String: String] = [:], headers: [String: String] = [:]
        var transport: String?, url: String?
        var index = 0
        var command: [String]?
        while index < words.count {
            var word = words[index]
            index += 1
            if word == "--" {
                command = Array(words[index...])
                break
            }
            // Past the name, the first plain word starts the command: its
            // own flags are its own.
            guard word.hasPrefix("-") else {
                plain.append(word)
                if plain.count == 2, address(word, name: nil) == nil {
                    command = [word] + words[index...]
                    plain.removeLast()
                    break
                }
                continue
            }
            var value: String?
            if word.hasPrefix("--"), let equals = word.firstIndex(of: "=") {
                value = String(word[word.index(after: equals)...])
                word = String(word[..<equals])
            }
            func next() -> String? {
                if let value { return value }
                guard index < words.count else { return nil }
                index += 1
                return words[index - 1]
            }
            switch word {
            case "-t", "--transport": transport = next()
            case "-s", "--scope": _ = next()
            case "--url": url = next()
            case "-e", "--env":
                // `-e A=1 B=2`: claude takes several after one flag.
                guard let first = next(), put(first, separator: "=", into: &environment) else {
                    return .failure(.unusable("an environment value in it isn't NAME=value"))
                }
                while index < words.count, words[index].hasPrefix("-") == false, isAssignment(words[index]) {
                    _ = put(words[index], separator: "=", into: &environment)
                    index += 1
                }
            case "-H", "--header":
                guard let header = next(), put(header, separator: ":", into: &headers) else {
                    return .failure(.unusable("a header in it isn't Name: value"))
                }
            case "--bearer-token-env-var":
                guard let variable = next() else { return .failure(.noServer) }
                headers["Authorization"] = "Bearer ${\(variable)}"
            case "--trust": break
            default: return .failure(.unusable("rv doesn't know its \(MCPDisplayedText.field(word)) option"))
            }
        }
        guard let name = plain.first else { return .failure(.noServer) }
        if let address = url ?? (plain.count > 1 ? plain[1] : nil) {
            guard var entry = address_(address, name: name) else { return .failure(.unusable("its address isn't https")) }
            entry.headers = headers
            if transport == "sse" { entry.remoteTransport = .sse }
            return .success(entry)
        }
        guard let command, let program = command.first else { return .failure(.noServer) }
        return .success(entry(name, .stdio(command: program, args: Array(command.dropFirst())), environment: environment))
    }

    private static func address_(_ text: String, name: String) -> MCPHostEntry? { address(text, name: name) }

    /// An `https` address, or `http` on this Mac.
    private static func address(_ text: String, name: String?) -> MCPHostEntry? {
        guard let url = URL(string: text), let host = url.host, url.user == nil, url.password == nil else { return nil }
        let local = ["localhost", "127.0.0.1", "::1"].contains(host)
        guard url.scheme == "https" || (url.scheme == "http" && local) else { return nil }
        return entry(name ?? self.name(for: .remote(url: text)), .remote(url: text))
    }

    private static func entry(_ name: String, _ transport: MCPTransport, environment: [String: String] = [:]) -> MCPHostEntry {
        MCPHostEntry(
            host: .cursor, scope: .user, configPath: file.path.path, name: name, transport: transport, environment: environment)
    }

    private static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    private static func put(_ text: String, separator: Character, into map: inout [String: String]) -> Bool {
        guard let at = text.firstIndex(of: separator), at != text.startIndex else { return false }
        map[text[..<at].trimmingCharacters(in: .whitespaces)] = text[text.index(after: at)...].trimmingCharacters(in: .whitespaces)
        return true
    }

    // MARK: Names

    /// A short name for a server nobody named: `notion` for
    /// mcp.notion.com, `resend` for resend-mcp.
    static func name(for transport: MCPTransport) -> String {
        switch transport {
        case .remote(let text):
            let labels = (URL(string: text)?.host ?? "").split(separator: ".").map(String.init)
                .filter { ["mcp", "www", "api", "server"].contains($0) == false }
            return cleaned(labels.first ?? "server")
        case .stdio(let command, let args):
            let package = args.first { $0.hasPrefix("-") == false && ["run", "exec", "dlx", "x"].contains($0) == false } ?? command
            var name = package.split(separator: "/").last.map(String.init) ?? package
            if let version = name.dropFirst().firstIndex(of: "@") { name = String(name[..<version]) }
            // `@scope/mcp`: the scope says whose it is.
            if ["mcp", "mcp-server", "server"].contains(name), package.hasPrefix("@"), let scope = package.dropFirst().split(separator: "/").first {
                name = String(scope)
            }
            for end in ["-mcp-server", "-server-mcp", "-mcp", "-server"] where name.hasSuffix(end) && name.count > end.count {
                name = String(name.dropLast(end.count))
                break
            }
            for start in ["mcp-server-", "server-", "mcp-"] where name.hasPrefix(start) && name.count > start.count {
                name = String(name.dropFirst(start.count))
                break
            }
            return cleaned(name)
        }
    }

    private static func cleaned(_ text: String) -> String {
        let kept = text.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" }
        return String(kept.prefix(48))
    }

    public static func isName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) && name.first?.isLetter != nil
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
            && name.first != "-" && name.first != "."
    }

    // MARK: Words

    /// The words of one copied shell command: quotes and `\` line ends as a
    /// shell reads them. Nil when it holds anything a shell would act on
    /// (`;`, `|`, `$(…)`, a second line): that is a script, not a setup.
    static func words(_ text: String) -> [String]? {
        var words: [String] = []
        var word = "", inWord = false
        var quote: Character?
        var characters = Array(text)[...]
        while let character = characters.popFirst() {
            if let open = quote {
                if character == open {
                    quote = nil
                } else if open == "\"", character == "\\", let next = characters.first, "\"\\$`\n".contains(next) {
                    characters.removeFirst()
                    if next != "\n" { word.append(next) }
                } else if open == "\"", character == "`" || (character == "$" && characters.first == "(") {
                    return nil
                } else {
                    word.append(character)
                }
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
                inWord = true
            case "\\":
                guard let next = characters.popFirst() else { return nil }
                if next != "\n" && next != "\r\n" {
                    word.append(next)
                    inWord = true
                }
            case " ", "\t":
                if inWord { words.append(word) }
                (word, inWord) = ("", false)
            case "\n", "\r\n", ";", "|", "&", "<", ">", "`", "(", ")":
                return nil
            case "$" where characters.first == "(" :
                return nil
            default:
                word.append(character)
                inWord = true
            }
        }
        guard quote == nil else { return nil }
        if inWord { words.append(word) }
        return words
    }
}
