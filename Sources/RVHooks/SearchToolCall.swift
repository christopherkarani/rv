import Foundation
import RVDomain

/// What an agent's own search tool answers with: `Grep`, `grep`,
/// `search_files`. Each runs ripgrep, so rv writes the `rg` that prints the
/// same and judges that. Checked on Claude Code 2.1.357, OpenCode 1.19.6, Pi
/// 1.9.1 and Hermes 0.19.0.
enum SearchToolCall {
    /// Nil: it answers with names only. A setting rv can't read counts as the
    /// one that shows more.
    static func printed(by payload: Data, host: HookHost) -> ShellCommand? {
        let call: JSONValue
        do {
            call = try JSONDecoder().decode(JSONValue.self, from: payload)
        } catch {
            call = .null
        }
        let input = call["tool_input"] ?? call["args"] ?? call["input"] ?? .null
        let mode = input["output_mode"]?.string
        if ["files_with_matches", "files_only", "count"].contains(mode) { return nil }
        // Claude Code answers with names unless told; the others with lines.
        if host == .claude, mode == nil { return nil }
        if host == .hermes, input["target"]?.string == "files" { return nil }

        var words = ["rg", "-n"]
        // Hermes leaves hidden files out, as `rg` does by itself.
        if host != .hermes { words.append("--hidden") }
        if isOn(input["-i"]) || isOn(input["ignoreCase"]) { words.append("-i") }
        if input["literal"]?.bool == true { words.append("-F") }
        for key in ["-A", "-B", "-C", "context"] {
            guard let value = input[key], value.isNull == false else { continue }
            let lines = value.int ?? value.string.flatMap { Int($0) } ?? 10_000
            words += [key == "context" ? "-C" : key, String(max(0, lines))]
        }
        if let type = input["type"]?.string, type.isEmpty == false { words += ["-t", ShellSyntax.quoted(type)] }
        for glob in globs(input) { words += ["-g", ShellSyntax.quoted(glob)] }
        // A pattern over several lines can show any of them.
        let pattern = input["multiline"]?.bool == true ? "" : input["pattern"]?.string ?? ""
        let path = input["path"]?.string ?? ""
        words += ["-e", ShellSyntax.quoted(pattern), "--", ShellSyntax.quoted(path.allSatisfy(\.isWhitespace) ? "." : path)]
        return ShellCommand(rawValue: words.joined(separator: " "))
    }

    private static func isOn(_ value: JSONValue?) -> Bool {
        value?.bool == true || value?.string == "true"
    }

    /// Claude Code takes several globs in one text: `*.ts !*.test.ts`.
    private static func globs(_ input: JSONValue) -> [String] {
        ["glob", "include", "file_glob"].compactMap { input[$0]?.string }.flatMap { text in
            text.split(whereSeparator: \.isWhitespace).flatMap { word in
                word.contains("{") ? [String(word)] : word.split(separator: ",").map(String.init)
            }
        }
    }
}
