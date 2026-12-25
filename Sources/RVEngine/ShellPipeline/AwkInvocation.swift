import Foundation

/// What an awk command line runs and reads.
struct AwkSources {
    struct Source {
        /// The program's text, or the file's name.
        var text: String
        /// Index of the word that holds it.
        var word: Int
    }

    /// Inline programs: every `-e`/`--source`, or the first operand.
    var programs: [Source] = []
    /// Program files (`-f`, `-E`), and libraries (`-i`).
    var files: [Source] = []
    var libraries: [Source] = []
    /// The words after the options, less the program.
    var operands: [String] = []
    /// An option no awk has: it may hide the program.
    var hasUnknownOption = false

    /// A program file that is stdin (`-f -`, `-f /dev/stdin`): unknowable.
    var readsStdin: Bool {
        (files + libraries).contains { file in
            file.text == "-" || file.text.hasPrefix("/dev/") || file.text.hasPrefix("/proc/")
                || file.text.hasPrefix("<(") || file.text.contains("$(") || file.text.contains("`")
        }
    }

    /// gawk `-i inplace[.awk]` or an `@include "inplace"` in the program
    /// rewrites its file operands.
    var editsInPlace: Bool {
        libraries.contains { basename($0.text).hasPrefix("inplace") }
            || programs.contains { $0.text.contains("@include") && $0.text.contains("inplace") }
    }
}

/// Reads the options of an awk line (`words` starts with the program name)
/// as gawk does: joined short options (`-be CODE`, `-iinplace`), long ones
/// cut short (`--sou=CODE`), and `-W NAME`, another spelling of `--NAME`.
func awkSources(_ words: [String]) -> AwkSources {
    var sources = AwkSources()
    var hasProgram = false
    var index = 1
    /// `value` is the option's own, nil when it is in the next word.
    func give(_ option: Character, _ value: String?) {
        var word = index
        if value == nil { index += 1; word = index }
        guard let text = value ?? (words.indices.contains(word) ? words[word] : nil) else { return }
        let source = AwkSources.Source(text: text, word: word)
        switch option {
        case "e":
            hasProgram = true
            sources.programs.append(source)
        case "f", "E":
            hasProgram = true
            sources.files.append(source)
        case "i":
            sources.libraries.append(source)
        case "W":
            long(text)
        default:
            break
        }
    }
    func long(_ body: String) {
        let name = String(body.prefix { $0 != "=" })
        let value = name.count < body.count ? String(body.dropFirst(name.count + 1)) : nil
        let names = Array(awkValuedNames.keys) + awkOtherNames
        let matches = names.contains(name) ? [name] : names.filter { $0.hasPrefix(name) }
        guard name.isEmpty == false, matches.count == 1 else {
            sources.hasUnknownOption = true
            return
        }
        if let option = awkValuedNames[matches[0]] { give(option, value) }
    }
    while index < words.count {
        let word = words[index]
        guard word.hasPrefix("-"), word.count > 1 else { break }
        if word == "--" {
            index += 1
            break
        }
        if word.hasPrefix("--") {
            long(String(word.dropFirst(2)))
        } else if ["-safe", "-version"].contains(word) == false {
            var rest = word.dropFirst()
            while let letter = rest.popFirst() {
                if "FfvWeEilZ".contains(letter) {
                    give(letter, rest.isEmpty ? nil : String(rest))
                    break
                }
                // Their value, if any, is the rest of the word.
                if "dDLpo".contains(letter) { break }
                if "bcCghIkMnNOPrsStV".contains(letter) == false {
                    sources.hasUnknownOption = true
                    break
                }
            }
        }
        index += 1
    }
    guard index < words.count else { return sources }
    if hasProgram == false {
        sources.programs.append(.init(text: words[index], word: index))
        index += 1
    }
    sources.operands = Array(words[index...])
    return sources
}

/// Long options that take a value, by the short one that does the same.
private let awkValuedNames: [String: Character] = [
    "assign": "v", "field-separator": "F", "file": "f", "source": "e", "exec": "E", "include": "i", "load": "l",
]
/// gawk's other long options, and what mawk takes after `-W`.
private let awkOtherNames = [
    "bignum", "characters-as-bytes", "compat", "copyleft", "copyright", "csv", "debug", "dump-variables", "gen-pot",
    "help", "lint", "lint-old", "no-optimize", "non-decimal-data", "optimize", "persist", "posix", "pretty-print",
    "profile", "re-interval", "sandbox", "trace", "traditional", "usage", "use-lc-numeric", "version",
    "dump", "interactive", "posix_space", "random", "sprintf", "traditional-regex",
]

/// The files an awk invocation's program prints over (`print > "out"`), nil
/// for one whose name it works out (`print > $1`).
func awkOverwrittenFiles(_ words: [String]) -> [String?] {
    awkSources(words).programs.flatMap { AwkProgramEffects($0.text).redirects }
        .filter { $0.appends == false }.map(\.file)
}
