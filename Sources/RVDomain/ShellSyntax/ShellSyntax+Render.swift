import Foundation
/// Renders a parsed script back to shell text. The rendering is canonical
/// (one spacing, `$(…)` for backticks, `${x}` for every parameter, compound
/// commands on one line, comments dropped) and reads back to the same
/// structure: for a parse with complete coverage, rendering, parsing and
/// rendering again gives the same text.
///
/// `word` may replace any word's text (a resolved reading); words inside
/// substitutions are offered to it too. Words that are a compound
/// command's syntax (`[[` operands and operators, case patterns, a `for`
/// name) are never offered.
extension ShellSyntax {
    public static func render(_ script: Script, word: @escaping (Word) -> String? = { _ in nil }) -> String {
        var renderer = Renderer(replace: word)
        let text = renderer.script(script).text
        guard let tail = renderer.tail else { return text }
        return text + "\n" + tail.body
    }

    /// The parts as written in a word, canonically.
    static func renderParts(_ parts: [WordPart]) -> String {
        var renderer = Renderer(replace: { _ in nil })
        return renderer.parts(parts, quoted: false)
    }

    /// Text that reads back as one word whose only argument is `text`.
    public static func quoted(_ text: String) -> String {
        let plain = text.isEmpty == false && text.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || "_./:@%+-,".utf8.contains(byte)
        }
        if plain { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    struct Renderer {
        let replace: (Word) -> String?
        /// Heredocs whose bodies follow the line being rendered.
        var pending: [Heredoc] = []
        /// The first unterminated heredoc. Its body runs to the end of the
        /// input, so it is written last, after every line, and the heredocs
        /// after it (empty, by the same rule) are not written at all.
        var tail: Heredoc?

        /// The script's lists, and whether the text ends with a heredoc
        /// body (so what follows must start on a new line).
        mutating func script(_ script: Script) -> (text: String, endsWithBody: Bool) {
            var text = ""
            var endsWithBody = false
            for (index, list) in script.lists.enumerated() {
                if index > 0 {
                    text += endsWithBody ? "\n" : (script.lists[index - 1].background ? " " : "; ")
                }
                text += andOr(list)
                if list.background { text += " &" }
                endsWithBody = flush(into: &text)
            }
            return (text, endsWithBody)
        }

        mutating func flush(into text: inout String) -> Bool {
            var wrote = false
            for heredoc in pending where tail == nil {
                guard heredoc.terminated else {
                    tail = heredoc
                    break
                }
                text += "\n" + heredoc.body
                if heredoc.body.isEmpty == false, heredoc.body.hasSuffix("\n") == false { text += "\n" }
                text += heredoc.delimiter
                wrote = true
            }
            pending = []
            return wrote
        }

        mutating func andOr(_ list: AndOrList) -> String {
            var text = pipeline(list.first)
            for link in list.rest {
                text += " " + link.connector.rawValue + " " + pipeline(link.pipeline)
            }
            return text
        }

        mutating func pipeline(_ pipeline: Pipeline) -> String {
            var pieces: [String] = []
            for command in pipeline.commands {
                pieces.append(self.command(command))
            }
            return (pipeline.negated ? "! " : "") + pieces.joined(separator: " | ")
        }

        /// A nested script and the separator its closer needs.
        mutating func body(_ script: Script) -> String {
            let rendered = self.script(script)
            if rendered.endsWithBody { return rendered.text + "\n" }
            // `cmd &` already ends the list; `&;` does not parse.
            return rendered.text + (script.lists.last?.background == true ? " " : "; ")
        }

        mutating func command(_ command: Command) -> String {
            switch command {
            case .simple(let simple):
                return self.simple(simple)
            case .subshell(let script, let bounds):
                let inner = self.script(script)
                return "( " + inner.text + (inner.endsWithBody ? "\n" : " ") + ")" + redirects(bounds.redirects)
            case .group(let script, let bounds):
                return "{ " + body(script) + "}" + redirects(bounds.redirects)
            case .function(let name, let script, let bounds):
                // `x=() {` reads as an array assignment, `x?()` as a glob
                // and `while() {` as a loop; the keyword form keeps any
                // other name a name.
                // A name ending in `$` or an extglob mark would join the
                // `()` into `$( )` or `@( )`; a blank keeps them apart.
                let plain = ShellSyntax.quoted(name) == name && Parser.reservedWords.contains(name) == false
                let joins = name.last.map { "$@?*+!".contains($0) } ?? false
                let head = (plain ? "" : "function ") + name + (joins ? " () " : "() ")
                return head + self.script(script).text + redirects(bounds.redirects)
            case .compound(let keyword, let words, let parts, let bounds):
                return compound(keyword, words, parts) + redirects(bounds.redirects)
            }
        }

        mutating func compound(_ keyword: String, _ words: [Word], _ parts: [Script]) -> String {
            switch keyword {
            case "if":
                var text = ""
                for (index, part) in parts.enumerated() {
                    if index == 0 {
                        text += "if "
                    } else if index.isMultiple(of: 2) {
                        text += index == parts.count - 1 ? "else " : "elif "
                    } else {
                        text += "then "
                    }
                    text += body(part)
                }
                return text + "fi"
            case "while", "until":
                return keyword + " " + (parts.first.map { body($0) } ?? "; ") + "do "
                    + (parts.dropFirst().first.map { body($0) } ?? "; ") + "done"
            case "for", "select":
                var header = keyword + " "
                if words.count == 1, case .arithmetic(let expression, _)? = words[0].parts.first {
                    header += "((" + expression + "))"
                } else {
                    // The loop name and `in` are syntax; the list is words.
                    header += self.words(Array(words.prefix(2)), context: .syntax)
                    if words.count > 2 { header += " " + self.words(Array(words.dropFirst(2))) }
                }
                return header + "; do " + (parts.first.map { body($0) } ?? "; ") + "done"
            case "case":
                var text = "case " + (words.first.map { self.word($0) } ?? "''") + " in"
                for (index, part) in parts.enumerated() {
                    let pattern = words.dropFirst().dropFirst(index).first.map { self.word($0, context: .syntax) } ?? "''"
                    let rendered = self.script(part)
                    text += " " + pattern + ") " + rendered.text + (rendered.endsWithBody ? "\n" : " ") + ";;"
                }
                return text + " esac"
            case "[[":
                return "[[ " + self.words(words, context: .syntax) + " ]]"
            case "((":
                if case .arithmetic(let expression, _)? = words.first?.parts.first { return "((" + expression + "))" }
                return "(( ))"
            default:
                return keyword + " " + self.words(words)
            }
        }

        mutating func words(_ words: [Word], context: Context = .command) -> String {
            var pieces: [String] = []
            for word in words {
                pieces.append(self.word(word, context: context))
            }
            return pieces.joined(separator: " ")
        }

        mutating func simple(_ simple: SimpleCommand) -> String {
            var pieces: [String] = []
            for assignment in simple.assignments {
                var text = assignment.name + (assignment.appends ? "+=" : "=")
                if let array = assignment.array {
                    text += "(" + words(array) + ")"
                } else {
                    text += word(assignment.value, context: .assignment)
                }
                pieces.append(text)
            }
            if pieces.isEmpty, simple.redirects.isEmpty == false, let head = simple.words.first,
               startsWithReservedWord(head)
            {
                // `>f }` runs a command named `}`; written first, it would
                // be read as the reserved word.
                let leading = redirects(simple.redirects)
                return String(leading.dropFirst()) + " " + words(simple.words)
            }
            pieces.append(words(simple.words))
            let joined = pieces.filter { $0.isEmpty == false }.joined(separator: " ")
            return joined + redirects(simple.redirects)
        }

        /// The word would be read as a reserved word in command position:
        /// it is one, or it is one glued to a `<(…)`, whose `<` ends it.
        func startsWithReservedWord(_ word: Word) -> Bool {
            guard case .literal(let text)? = word.parts.first, Parser.reservedWords.contains(text) else { return false }
            guard word.parts.count > 1 else { return true }
            if case .processSubstitution = word.parts[1] { return true }
            return false
        }

        mutating func redirects(_ redirects: [Redirect]) -> String {
            var text = ""
            for redirect in redirects {
                text += " "
                if let fd = redirect.fd { text += String(fd) }
                if let name = redirect.fdName { text += "{" + name + "}" }
                text += redirect.op.rawValue
                if let target = redirect.target {
                    text += " " + word(target, context: redirect.heredoc == nil ? .command : .delimiter)
                }
                if let heredoc = redirect.heredoc { pending.append(heredoc) }
            }
            return text
        }

        enum Context {
            case command
            case assignment
            case delimiter
            /// A word that is part of a compound command's syntax: a `[[`
            /// operand or operator, a case pattern, a `for` name. Never
            /// offered to the replacement.
            case syntax
        }

        mutating func word(_ word: Word, context: Context = .command) -> String {
            if context == .command, let replaced = replace(word) { return replaced }
            return parts(word.parts, quoted: false)
        }

        mutating func parts(_ parts: [WordPart], quoted: Bool) -> String {
            var text = ""
            for part in parts {
                let piece = self.part(part, quoted: quoted)
                // A literal `$` before a backtick substitution, which now
                // renders as `$(…)`, must not join it into `$$`.
                if piece.hasPrefix("$"), text.hasSuffix("$"), text.hasSuffix("\\$") == false {
                    text.removeLast()
                    text += "\\$"
                }
                text += piece
            }
            return text
        }

        mutating func part(_ part: WordPart, quoted: Bool) -> String {
            switch part {
            case .literal(let text):
                // An unquoted literal backslash only survives at the end of
                // the text; written escaped it stays one character.
                return quoted ? text : text.replacingOccurrences(of: "\\", with: "\\\\")
            case .singleQuoted(let text):
                return "'" + text + "'"
            case .doubleQuoted(let inner):
                return "\"" + parts(inner, quoted: true) + "\""
            case .escaped(let character):
                return "\\" + String(character)
            case .lineContinuation:
                return "\\\n"
            case .ansiC(let raw, _):
                return "$'" + raw + "'"
            case .parameter(let parameter):
                return "${" + parameter.name + (parameter.op ?? "") + parts(parameter.operand, quoted: quoted) + "}"
            case .commandSubstitution(let script, _):
                return "$( " + nested(script) + ")"
            case .arithmetic(let expression, _):
                return "$((" + expression + "))"
            case .processSubstitution(let script, let out):
                return (out ? ">( " : "<( ") + nested(script) + ")"
            case .brace(let alternatives):
                var pieces: [String] = []
                for alternative in alternatives {
                    pieces.append(parts(alternative, quoted: false))
                }
                return "{" + pieces.joined(separator: ",") + "}"
            case .glob(let text):
                return text
            case .tilde(let user):
                return "~" + (user ?? "")
            }
        }

        /// A substitution body: its own heredocs stay inside it.
        mutating func nested(_ script: Script) -> String {
            let outer = pending
            pending = []
            let rendered = self.script(script)
            pending = outer
            return rendered.text + (rendered.endsWithBody ? "\n" : " ")
        }
    }
}

extension ShellSyntax {
    /// Merges adjacent literal parts.
    static func coalesced(_ parts: [WordPart]) -> [WordPart] {
        var out: [WordPart] = []
        out.reserveCapacity(parts.count)
        for part in parts {
            if case .literal(let next) = part, case .literal(let previous)? = out.last {
                out[out.count - 1] = .literal(previous + next)
            } else {
                out.append(part)
            }
        }
        return out
    }
}
