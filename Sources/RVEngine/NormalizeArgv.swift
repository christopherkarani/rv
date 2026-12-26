import Foundation
import RVDomain

/// True when a short sudo option (or cluster ending in one) takes the next
/// word as its value. The letters are a superset of what any one sudo build
/// accepts: consuming a word that was really argv0 only moves argv0 later,
/// which never hides an operand.
func sudoFlagTakesValue(_ option: String) -> Bool {
    shortClusterConsumesValue(option, valueLetters: launcherOptions("sudo")?.valued ?? [])
}

/// How one `env` option word shapes the words after it.
enum EnvOptionShape: Equatable {
    /// No value, or its value is attached (`-i`, `--unset=NAME`, `-uNAME`).
    case flag
    /// The next word is the value (`-u NAME`, `--ch DIR`, `-a NAME`).
    case valueNext(chdir: Bool)
    /// A working-directory change whose directory is attached.
    case chdirAttached(String)
    /// `-S`/`--split-string`: the rest is a command string env splits.
    case splitString
    /// Not an option env accepts unambiguously. Which later word is argv0
    /// is unknown, so callers must not guess (no masking, no stripping).
    case unknown
}

/// Classifies one env word that starts with `-` (`-` alone means `-i`).
func envOptionShape(_ option: String) -> EnvOptionShape {
    if option == "-" { return .flag }
    guard option.hasPrefix("-"), let read = launcherOptions("env").flatMap({ readOption($0, option) }) else { return .unknown }
    switch read.name {
    case "S", "split-string": return .splitString
    case "C", "chdir": return read.attached.map(EnvOptionShape.chdirAttached) ?? .valueNext(chdir: true)
    case nil: return .flag
    default: return read.takesNext ? .valueNext(chdir: false) : .flag
    }
}

func stripSudo(_ text: String) -> String? {
    let (word, rest) = firstWord(text)
    guard basename(word) == "sudo" else { return nil }
    var remaining = rest
    while !remaining.isEmpty {
        let (option, after) = firstWord(remaining)
        guard option.hasPrefix("-") else { break }
        if option == "--" {
            remaining = after
            break
        }
        if option.hasPrefix("--") {
            return nil
        }
        remaining = after
        if sudoFlagTakesValue(option) {
            guard remaining.isEmpty == false else { return nil }
            remaining = firstWord(remaining).rest
        }
    }
    return remaining.isEmpty ? nil : remaining
}

func stripEnv(_ text: String) -> String? {
    let (word, rest) = firstWord(text)
    guard basename(word) == "env" else { return nil }
    var remaining = rest
    while !remaining.isEmpty {
        let (option, after) = firstWord(remaining)
        if option.hasPrefix("-") {
            switch envOptionShape(option) {
            case .unknown:
                // Which word is argv0 is unknown: leave the view unstripped.
                return nil
            case .splitString:
                // `-S STR` is the command itself, split by env: the view
                // shows its words, so skipping one would hide the argv0.
                break
            case .valueNext:
                guard after.isEmpty == false else { return nil }
                remaining = firstWord(after).rest
                continue
            case .flag, .chdirAttached:
                remaining = after
                continue
            }
        }
        if option.contains("="), option.hasPrefix("-") == false {
            remaining = after
            continue
        }
        if option.hasPrefix("-") {
            remaining = after
            continue
        }
        break
    }
    return remaining.isEmpty ? nil : remaining
}

func stripCommandWrapper(_ text: String) -> String? {
    let (word, rest) = firstWord(text)
    guard basename(word) == "command" else { return nil }
    let (option, after) = firstWord(rest)
    if option == "-v" || option == "-V" {
        return nil
    }
    if option.hasPrefix("-") {
        return after.isEmpty ? nil : after
    }
    return rest.isEmpty ? nil : rest
}

func stripLeadingBackslash(_ text: String) -> String? {
    let trimmed = text.trimmed(.whitespaces)
    guard trimmed.hasPrefix("\\") else { return nil }
    let rest = String(trimmed.dropFirst())
    let (word, _) = firstWord(rest)
    guard !word.isEmpty,
          word.unicodeScalars.allSatisfy({
              $0.properties.isAlphabetic || ("0"..."9").contains(Character($0))
                  || $0 == "_" || $0 == "-" || $0 == "."
          })
    else {
        return nil
    }
    return rest
}

func stripAbsolutePathOnArgv0(_ text: String) -> String {
    let (word, rest) = firstWord(text)
    guard looksLikeAbsoluteExecutable(word) else { return text }
    let base = basename(word)
    return rest.isEmpty ? base : "\(base) \(rest)"
}

// Internal: the invocation-prefix recorder (NormalizeInvocation) must apply
// the exact argv0-strip condition the view applies.
func looksLikeAbsoluteExecutable(_ word: String) -> Bool {
    guard word.contains("/") else { return false }
    if isRedirectToken(word) { return false }
    return word.hasPrefix("/") || word.hasPrefix("./") || word.hasPrefix("../")
}

private func isRedirectToken(_ word: String) -> Bool {
    if word.hasPrefix(">") || word.hasPrefix("<") || word.hasPrefix("&>") || word.hasPrefix(">&")
        || word.hasPrefix(":>")
    {
        return true
    }
    var index = word.startIndex
    while index < word.endIndex, word[index].isNumber {
        index = word.index(after: index)
    }
    return index > word.startIndex && index < word.endIndex && word[index] == ">"
}
