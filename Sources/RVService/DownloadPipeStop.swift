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
/// whose output is the next stage's stdin, and that stage is a shell. Text
/// that only names one (`echo 'curl x | sh'`, a commit message) is quoted
/// and never splits into stages.
enum DownloadPipeStop {
    static let fetchers: Set<String> = ["curl", "wget"]
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]

    /// Launchers that run the next word as the program.
    private static let launchers: Set<String> = ["sudo", "doas", "command", "exec", "env", "time", "nice", "nohup"]

    /// Whether `command` pipes a download into a shell.
    /// A heredoc body no shell reads is data (`selfProtectionLaunchView`).
    static func matches(_ command: String) -> Bool {
        for pipeline in pipelines(selfProtectionLaunchView(command)) where pipeline.count > 1 {
            for (producer, consumer) in zip(pipeline, pipeline.dropFirst()) {
                if let fetch = program(producer), fetchers.contains(fetch),
                   let run = program(consumer), shells.contains(run)
                {
                    return true
                }
            }
        }
        return false
    }

    /// The program a stage runs, past launchers, their options and
    /// `NAME=value` words, path stripped; nil when its head is not a plain
    /// word (`$X`, a quote).
    private static func program(_ words: [String]) -> String? {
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
        return baseName(head)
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
            case "{", "}" where word.isEmpty == false:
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
