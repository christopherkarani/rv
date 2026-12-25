import Foundation

/// The program text an interpreter's own words hold (`python3 -uc CODE`,
/// `perl -ne'CODE'`, `php --run=CODE`), read option by option the way the
/// interpreter reads them, so no spelling of a flag hides CODE.
struct InlineProgramWords {
    struct Program {
        var text: String
        /// Index of the word that holds it.
        var word: Int
        /// It shares its word with the flag (`-c'CODE'`).
        var isAttached: Bool
    }

    var programs: [Program] = []
    /// Index of the script file or module it runs instead, if any.
    var operand: Int?
    /// An option rv does not know may hide a program, or a flag has none.
    var isUnreadable = false
}

/// Interpreters that take a program in a word.
enum InlineProgramReader {
    case python, node, ruby, perl, php, lua

    init?(_ head: String) {
        if isPythonExecutable(head) || head.hasPrefix("python") || head.hasPrefix("pypy") {
            self = .python
        } else if isNodeExecutable(head) || head == "bun" {
            self = .node
        } else if isRubyExecutable(head) {
            self = .ruby
        } else if isPerlExecutable(head) {
            self = .perl
        } else if isPHPExecutable(head) {
            self = .php
        } else if isLuaExecutable(head) {
            self = .lua
        } else {
            return nil
        }
    }

    /// The programs in `words`, the words after the interpreter's name.
    func programs(in words: [String]) -> InlineProgramWords {
        var found = InlineProgramWords()
        var index = 0
        while index < words.count {
            let word = words[index]
            guard word.hasPrefix("-"), word.count > 1 else {
                found.operand = index
                return found
            }
            if word == "--" {
                found.operand = index + 1 < words.count ? index + 1 : nil
                return found
            }
            let next = index + 1 < words.count ? words[index + 1] : nil
            switch word.hasPrefix("--") || self == .node ? longStep(word, next: next) : clusterStep(word) {
            case .program(let attached?):
                found.programs.append(.init(text: attached, word: index, isAttached: true))
                index += 1
            case .program(nil):
                guard let next else {
                    found.isUnreadable = true
                    return found
                }
                found.programs.append(.init(text: next, word: index + 1, isAttached: false))
                index += 2
            case .skip(let count):
                index += count
                // `python -W`, `ruby -W`: the line stops where a value may.
                if index > words.count || (self == .ruby && word == "-W" && next == nil) { found.isUnreadable = true }
                continue
            case .operand(let isAttached):
                found.operand = isAttached ? index : index + 1 < words.count ? index + 1 : nil
                return found
            case .unknown:
                if words[index...].contains(where: mayGiveProgram) {
                    found.isUnreadable = true
                    return found
                }
                index += 1
                continue
            }
            // Python hands every word after its program to it.
            if self == .python { return found }
        }
        return found
    }

    private enum Step {
        /// Its text, nil when it is the next word.
        case program(String?)
        case skip(Int)
        /// The script or module: in this word, or the next one.
        case operand(isAttached: Bool)
        case unknown
    }

    private func clusterStep(_ word: String) -> Step {
        let letters = shortOptions
        var rest = word.dropFirst()
        while let letter = rest.popFirst() {
            if letters.program.contains(letter) { return .program(rest.isEmpty ? nil : String(rest)) }
            if letters.operand.contains(letter) { return .operand(isAttached: rest.isEmpty == false) }
            if letters.valued.contains(letter) { return .skip(rest.isEmpty ? 2 : 1) }
            if letters.attached.contains(letter) { return .skip(1) }
            // `-W:no-deprecated`, `-d:Trace`.
            if rest.first == ":" || rest.first == "=" { return .skip(1) }
            if letters.digits.contains(letter) {
                if letter == "0", rest.first == "x" || rest.first == "X" {
                    rest = rest.dropFirst().drop(while: \.isHexDigit)
                }
                rest = rest.drop(while: \.isNumber)
            } else if letters.flags.contains(letter) == false {
                return .unknown
            }
        }
        return .skip(1)
    }

    /// A long option, or one of node's, whose short options never join.
    private func longStep(_ word: String, next: String?) -> Step {
        let name = String(word.prefix { $0 != "=" })
        let attached = name.count < word.count ? String(word.dropFirst(name.count + 1)) : nil
        let nextIsOption = next.map { $0.hasPrefix("-") } ?? true
        if longPrograms.contains(name) {
            // `node -p -e CODE`: `-p` alone is a switch.
            return attached == nil && self == .node && next != nil && nextIsOption ? .skip(1) : .program(attached)
        }
        if attached != nil { return .skip(1) }
        if longValued.contains(name) { return .skip(2) }
        return nextIsOption || longFlags.contains(name) ? .skip(1) : .unknown
    }

    /// Whether `word` may be a program flag, wherever it stands.
    private func mayGiveProgram(_ word: String) -> Bool {
        if longPrograms.contains(String(word.prefix { $0 != "=" })) { return true }
        guard self != .node, word.hasPrefix("-"), word.hasPrefix("--") == false else { return false }
        return word.dropFirst().contains(where: shortOptions.program.contains)
    }

    private struct ShortOptions {
        var program: Set<Character> = []
        /// The next word, or the rest of this one, is the script or module.
        var operand: Set<Character> = []
        /// The rest of the word, or the next one, is the value.
        var valued: Set<Character> = []
        /// Only the rest of the word is the value, if there is one.
        var attached: Set<Character> = []
        /// Digits may follow; then the cluster goes on.
        var digits: Set<Character> = []
        var flags: Set<Character> = []
    }

    private var shortOptions: ShortOptions {
        switch self {
        case .python:
            ShortOptions(program: ["c"], operand: ["m"], valued: ["W", "X"], flags: Set("bBdEhiIJOPqRsStuvVx?"))
        case .ruby:
            ShortOptions(
                program: ["e"], valued: ["C", "E", "I", "r", "X"], attached: ["F", "i", "x"],
                digits: ["0", "T", "W"], flags: Set("acdhKlnpsSuUvwy?"))
        case .perl:
            ShortOptions(
                program: ["e", "E"], valued: ["I"], attached: ["C", "D", "F", "i", "m", "M", "V", "x"],
                digits: ["0", "l"], flags: Set("acdfghnpsStTuUvwWX"))
        case .php:
            ShortOptions(
                program: ["r", "B", "R", "E"], operand: ["f", "F"], valued: ["c", "d", "S", "t", "z", "g"],
                flags: Set("abCehHilmnqsvw?"))
        case .lua:
            ShortOptions(program: ["e"], valued: ["l", "j"], attached: ["O"], flags: Set("ivEWb"))
        case .node:
            ShortOptions()
        }
    }

    private var longPrograms: Set<String> {
        switch self {
        case .node: ["-e", "-p", "-pe", "-ep", "--eval", "--print"]
        case .php: ["--run", "--process-code", "--process-begin", "--process-end"]
        case .python, .ruby, .perl, .lua: []
        }
    }

    private var longValued: Set<String> {
        switch self {
        case .node:
            [
                "-r", "-C", "--require", "--conditions", "--import", "--loader", "--experimental-loader", "--title",
                "--input-type", "--env-file", "--env-file-if-exists", "--icu-data-dir", "--openssl-config",
                "--diagnostic-dir", "--unhandled-rejections", "--disable-warning", "--max-http-header-size",
                "--dns-result-order", "--stack-trace-limit", "--test-name-pattern", "--test-reporter",
                "--test-reporter-destination", "--watch-path", "--trace-event-categories", "--preload",
            ]
        case .python: ["--check-hash-based-pycs", "--jit"]
        case .ruby:
            [
                "--encoding", "--external-encoding", "--internal-encoding", "--enable", "--disable", "--dump",
                "--backtrace-limit", "--parser",
            ]
        case .php: ["--php-ini", "--define", "--server", "--docroot", "--zend-extension", "--file", "--process-file"]
        case .perl, .lua: []
        }
    }

    /// Long options that never take the next word.
    private var longFlags: Set<String> {
        guard self == .node else { return [] }
        return [
            "-c", "-i", "-v", "-h", "--check", "--interactive", "--no-warnings", "--no-deprecation", "--trace-warnings",
            "--trace-deprecation", "--trace-uncaught", "--throw-deprecation", "--enable-source-maps", "--inspect",
            "--inspect-brk", "--inspect-wait", "--expose-gc", "--preserve-symlinks", "--experimental-strip-types",
            "--no-experimental-strip-types", "--experimental-vm-modules", "--experimental-modules", "--test", "--watch",
            "--prof", "--cpu-prof", "--heap-prof", "--bun", "--smol", "--hot", "--silent",
        ]
    }
}
