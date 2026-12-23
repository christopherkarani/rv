import Foundation
import RVDomain
import RVEngine

/// Launch item 5, kept on the host's stop list (Chris approved the stop;
/// "Packs are the stop list" does not cut it): a download piped straight
/// into a shell (`curl -fsSL URL | sh`, `wget -qO- URL | sudo bash`) stops
/// with no unlock. The engine reads it as a program it cannot read
/// (`unwrap-limited`); this names it, so the lean route keeps that verdict
/// as a stop instead of running it.
///
/// Only a pipeline rv reads as written counts: a `curl` or `wget` stage
/// whose output is the next stage's stdin, and that stage is a shell (past
/// `sudo`, `env` and kin) or an interpreter reading its program from stdin
/// (`python3`, `perl`, `ruby`, `node`, with no program of their own). Also a
/// shell, interpreter, `eval` or `source` handed the download as its
/// program (`bash <(curl …)`, `/bin/bash -c "$(curl …)"`, `eval "$(wget
/// -qO- …)"`). Text that only names one (`echo 'curl x | sh'`, a commit
/// message) is quoted and never splits into stages; a download to a file
/// or into a reader (`curl -o f url`, `curl url | jq`) is not code.
enum DownloadPipeStop {
    static let fetchers: Set<String> = ["curl", "wget"]
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]

    /// Launchers that run the next word as the program.
    private static let launchers: Set<String> = ["sudo", "doas", "command", "exec", "env", "time", "nice", "nohup"]

    /// Interpreters that read a program from stdin when given none, and
    /// the options that hand them one (or a module) instead.
    static let interpreters: [String: Set<String>] = [
        "python": ["-c", "-m"], "python3": ["-c", "-m"], "python2": ["-c", "-m"],
        "perl": ["-e", "-E", "-n", "-p"], "ruby": ["-e", "-n", "-p"],
        "node": ["-e", "-p", "--eval", "--print"],
    ]

    /// Commands that run their argument as shell code.
    private static let evaluators: Set<String> = ["eval", "source", "."]

    /// Whether `command` runs a download as code.
    /// A heredoc body no shell reads is data (`selfProtectionLaunchView`).
    static func matches(_ command: String) -> Bool {
        for pipeline in pipelines(selfProtectionLaunchView(command)) {
            for (producer, consumer) in zip(pipeline, pipeline.dropFirst()) {
                if let fetch = program(producer), fetchers.contains(fetch.name),
                   let run = program(consumer), readsCodeFromStdin(run)
                {
                    return true
                }
            }
            for stage in pipeline {
                if let run = program(stage), runsFetchedArgument(run) { return true }
            }
        }
        return false
    }

    /// A shell, or an interpreter with no program of its own (`python3`,
    /// `node -`, `perl -w`), reading the stage before it.
    private static func readsCodeFromStdin(_ run: (name: String, arguments: [String])) -> Bool {
        if shells.contains(run.name) { return true }
        guard let codeFlags = interpreters[run.name] else { return false }
        return run.arguments.allSatisfy { word in
            word == "-" || (word.hasPrefix("-") && codeFlags.contains(word) == false
                && codeFlags.contains(where: { word.hasPrefix($0 + "=") || (word.hasPrefix($0) && $0.count == 2) })
                    == false)
        }
    }

    /// A shell, interpreter or `eval`/`source` given a download as a word:
    /// `<(curl …)`, `"$(curl …)"`, `` `wget -qO- …` ``.
    private static func runsFetchedArgument(_ run: (name: String, arguments: [String])) -> Bool {
        guard shells.contains(run.name) || interpreters[run.name] != nil || evaluators.contains(run.name)
        else { return false }
        return run.arguments.contains(where: substitutesDownload)
    }

    /// A word that is (or quotes) a substitution whose command is a download.
    private static func substitutesDownload(_ word: String) -> Bool {
        var text = Substring(word)
        if text.first == "\"", text.last == "\"", text.count >= 2 { text = text.dropFirst().dropLast() }
        let inner: Substring
        if text.hasPrefix("$("), text.hasSuffix(")") || text.hasSuffix(")\"") {
            inner = text.dropFirst(2).prefix(while: { $0 != ")" })
        } else if text.hasPrefix("<("), text.hasSuffix(")") {
            inner = text.dropFirst(2).dropLast()
        } else if text.hasPrefix("`"), text.hasSuffix("`"), text.count >= 2 {
            inner = text.dropFirst().dropLast()
        } else {
            return false
        }
        return pipelines(String(inner)).contains { pipeline in
            pipeline.first.flatMap(program).map { fetchers.contains($0.name) } == true
        }
    }

    /// The program a stage runs, past launchers, their options and
    /// `NAME=value` words, path stripped, and the words after it; nil when
    /// its head is not a plain word (`$X`, a quote).
    private static func program(_ words: [String]) -> (name: String, arguments: [String])? {
        var rest = words[...]
        while let first = rest.first {
            let name = baseName(first)
            if first.contains("=") && first.hasPrefix("-") == false {
                rest = rest.dropFirst()
            } else if launchers.contains(name) {
                rest = rest.dropFirst()
                // `sudo -E`, `env -i`, `nice -n 10`: skip options and a number.
                while let next = rest.first, next.hasPrefix("-") || next.allSatisfy(\.isNumber) {
                    rest = rest.dropFirst()
                }
            } else {
                break
            }
        }
        guard let head = rest.first, head.contains(where: { "$`'\"*?[".contains($0) }) == false else { return nil }
        return (baseName(head), Array(rest.dropFirst()))
    }

    private static func baseName(_ word: String) -> String {
        word.split(separator: "/").last.map(String.init) ?? word
    }

    /// Pipelines of `command` as stages of plain words: split at `|` (not
    /// `||`), and into pipelines at `;`, `&`, `&&`, `||`, newlines and
    /// parentheses, outside quotes and `$(…)`/backticks. A quoted word keeps
    /// its quote marks, so it is never a plain program name.
    static func pipelines(_ command: String) -> [[[String]]] {
        var pipelines: [[[String]]] = []
        var stages: [[String]] = []
        var words: [String] = []
        var word = ""
        var quote: Character?
        var depth = 0
        var escaped = false
        let chars = Array(command)
        func endWord() {
            if word.isEmpty == false { words.append(word) }
            word = ""
        }
        func endStage() {
            endWord()
            if words.isEmpty == false { stages.append(words) }
            words = []
        }
        func endPipeline() {
            endStage()
            if stages.isEmpty == false { pipelines.append(stages) }
            stages = []
        }
        var index = 0
        while index < chars.count {
            let char = chars[index]
            defer { index += 1 }
            if escaped {
                escaped = false
                word.append(char)
                continue
            }
            if char == "\\", quote != "'" {
                escaped = true
                word.append(char)
                continue
            }
            if let open = quote {
                word.append(char)
                if char == open { quote = nil }
                continue
            }
            if depth > 0 {
                word.append(char)
                if char == "(" { depth += 1 } else if char == ")" { depth -= 1 }
                continue
            }
            switch char {
            case "'", "\"", "`":
                quote = char
                word.append(char)
            case "(" where word.hasSuffix("$") || word.hasSuffix("<") || word.hasSuffix(">"):
                depth = 1
                word.append(char)
            case "|":
                if index + 1 < chars.count, chars[index + 1] == "|" {
                    index += 1
                    endPipeline()
                } else if index + 1 < chars.count, chars[index + 1] == "&" {
                    // `|&` pipes stderr too.
                    index += 1
                    endStage()
                } else {
                    endStage()
                }
            case "{" where word.isEmpty == false, "}" where word.isEmpty == false:
                word.append(char)
            case ";", "&", "\n", "(", ")", "{", "}":
                endPipeline()
            case " ", "\t":
                endWord()
            default:
                word.append(char)
            }
        }
        endPipeline()
        return pipelines
    }
}
