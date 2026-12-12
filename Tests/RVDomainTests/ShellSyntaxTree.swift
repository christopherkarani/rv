import RVDomain

/// A compact, unambiguous print of a parse for golden tests.
///
/// Parts: `L"x"` literal, `S"x"` single-quoted, `D[…]` double-quoted,
/// `E"x"` escaped, `C` line continuation, `A"raw"="decoded"` ANSI-C (`=nil`
/// when not modelled), `P{name op operand}` parameter (`q` suffix when
/// quoted), `$(…)` and `` `(…)` `` substitutions, `M"…"` arithmetic,
/// `<(…)` / `>(…)` process substitutions, `B{a,b}` brace, `G"*"` glob,
/// `T~user` tilde. A word's parts are joined with `+`.
enum ShellSyntaxTree {
    static func of(_ text: String) -> String {
        script(ShellSyntax.parse(text).script)
    }

    static func script(_ script: ShellSyntax.Script) -> String {
        script.lists.map { list in
            var text = list.pipelines.indices.map { index -> String in
                let pipeline = list.pipelines[index]
                let prefix = index == 0 ? "" : " " + list.rest[index - 1].connector.rawValue + " "
                return prefix + (pipeline.negated ? "! " : "") + pipeline.commands.map(command).joined(separator: " | ")
            }.joined()
            if list.background { text += " &" }
            return text
        }.joined(separator: " ; ")
    }

    static func command(_ command: ShellSyntax.Command) -> String {
        switch command {
        case .simple(let simple):
            var items: [String] = simple.assignments.map(assignment)
            items += simple.words.map(word)
            items += simple.redirects.map(redirect)
            return "simple(" + items.joined(separator: " ") + ")"
        case .subshell(let body, let bounds):
            return "subshell(" + script(body) + ")" + redirects(bounds.redirects)
        case .group(let body, let bounds):
            return "group(" + script(body) + ")" + redirects(bounds.redirects)
        case .function(let name, let body, let bounds):
            return "function " + name + "(" + script(body) + ")" + redirects(bounds.redirects)
        case .compound(let keyword, let words, let parts, let bounds):
            return keyword + "[" + words.map(word).joined(separator: " ") + "]("
                + parts.map(script).joined(separator: " / ") + ")" + redirects(bounds.redirects)
        }
    }

    static func redirects(_ redirects: [ShellSyntax.Redirect]) -> String {
        redirects.isEmpty ? "" : " " + redirects.map(redirect).joined(separator: " ")
    }

    static func assignment(_ assignment: ShellSyntax.Assignment) -> String {
        let value = assignment.array.map { "(" + $0.map(word).joined(separator: " ") + ")" } ?? word(assignment.value)
        let expansions = assignment.expansions.isEmpty ? "" : "{" + parts(assignment.expansions) + "}"
        return assignment.name + expansions + (assignment.appends ? "+=" : "=") + value
    }

    static func redirect(_ redirect: ShellSyntax.Redirect) -> String {
        var text = (redirect.fd.map(String.init) ?? "") + (redirect.fdName.map { "{" + $0 + "}" } ?? "")
        text += redirect.op.rawValue + (redirect.target.map(word) ?? "?")
        if let heredoc = redirect.heredoc {
            text += "<<" + (heredoc.quoted ? "quoted " : "") + parts(heredoc.parts) + (heredoc.terminated ? "" : " unterminated") + ">>"
        }
        return text
    }

    static func word(_ word: ShellSyntax.Word) -> String {
        word.parts.isEmpty ? "''" : parts(word.parts)
    }

    static func parts(_ parts: [ShellSyntax.WordPart]) -> String {
        parts.map(part).joined(separator: "+")
    }

    static func part(_ part: ShellSyntax.WordPart) -> String {
        switch part {
        case .literal(let text): "L" + text.debugDescription
        case .singleQuoted(let text): "S" + text.debugDescription
        case .doubleQuoted(let inner): "D[" + parts(inner) + "]"
        case .escaped(let character): "E" + String(character).debugDescription
        case .lineContinuation: "C"
        case .ansiC(let raw, let decoded): "A" + raw.debugDescription + "=" + (decoded?.debugDescription ?? "nil")
        case .parameter(let parameter):
            "P{" + parameter.name + (parameter.expansions.isEmpty ? "" : "{" + parts(parameter.expansions) + "}")
                + (parameter.op.map { " " + $0 } ?? "")
                + (parameter.operand.isEmpty ? "" : " " + parts(parameter.operand)) + "}" + (parameter.quoted ? "q" : "")
        case .commandSubstitution(let body, let backtick): (backtick ? "`(" : "$(") + script(body) + ")"
        case .arithmetic(let expression, let expansions):
            "M" + expression.debugDescription + (expansions.isEmpty ? "" : "{" + parts(expansions) + "}")
        case .processSubstitution(let body, let out): (out ? ">(" : "<(") + script(body) + ")"
        case .brace(let alternatives): "B{" + alternatives.map { $0.isEmpty ? "''" : parts($0) }.joined(separator: ",") + "}"
        case .glob(let text): "G" + text.debugDescription
        case .tilde(let user): "T~" + (user ?? "")
        }
    }
}
