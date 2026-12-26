/// Walks over a parsed script. Recursion follows the tree, whose depth the
/// parse budget bounds.
extension ShellSyntax.Script {
    /// Every simple command, an outer command before the commands in its
    /// substitutions, including compound and function bodies, process
    /// substitutions and the substitutions in unquoted heredoc bodies.
    public var simpleCommands: [ShellSyntax.SimpleCommand] {
        var out: [ShellSyntax.SimpleCommand] = []
        ShellSyntax.visit(self) { out.append($0) }
        return out
    }

    /// The commands of every pipeline of every list, in order, without
    /// descending into compound bodies or substitutions.
    public var topLevelCommands: [ShellSyntax.Command] {
        lists.flatMap { $0.pipelines.flatMap(\.commands) }
    }

    /// This script and every script inside it, an outer one before its own.
    public var everyScript: [ShellSyntax.Script] {
        [self] + topLevelCommands.flatMap(\.innerScripts).flatMap(\.everyScript)
    }
}

extension ShellSyntax.Command {
    /// The scripts one level inside this command: a group's, a loop's, a
    /// function's, and those of the substitutions in a simple command, in a
    /// loop's or test's own words and in a compound command's redirects.
    public var innerScripts: [ShellSyntax.Script] {
        var out: [ShellSyntax.Script] = []
        switch self {
        case .simple: return substitutionBodies
        case .subshell(let inner, _), .group(let inner, _), .function(_, let inner, _): out = [inner]
        case .compound(_, let words, let parts, _):
            out = parts
            ShellSyntax.visit(words.flatMap(\.parts), { _ in }, substitution: { out.append($0); return false })
        }
        ShellSyntax.visit(redirects, { _ in }, substitution: { out.append($0); return false })
        return out
    }

    /// The redirects on this command itself: `{ …; } > f` has one.
    public var redirects: [ShellSyntax.Redirect] {
        switch self {
        case .simple(let simple): simple.redirects
        case .subshell(_, let bounds), .group(_, let bounds), .function(_, _, let bounds), .compound(_, _, _, let bounds):
            bounds.redirects
        }
    }

    /// The bodies of the command and process substitutions bash runs for
    /// this command, in order: in words, assignments, redirect targets,
    /// parameter operands, arithmetic and unquoted heredoc bodies, and in
    /// compound and function bodies. A substitution inside one of these
    /// bodies is not listed; it is in that body's own commands.
    public var substitutionBodies: [ShellSyntax.Script] {
        var out: [ShellSyntax.Script] = []
        ShellSyntax.visit(self, { _ in }, substitution: { out.append($0); return false })
        return out
    }
}

extension ShellSyntax {
    /// `substitution` sees each substitution body first and says whether
    /// to walk into it.
    typealias Substitution = (Script) -> Bool

    static func visit(_ script: Script, _ body: (SimpleCommand) -> Void, substitution: Substitution = { _ in true }) {
        for list in script.lists {
            for pipeline in list.pipelines {
                for command in pipeline.commands {
                    visit(command, body, substitution: substitution)
                }
            }
        }
    }

    static func visit(_ command: Command, _ body: (SimpleCommand) -> Void, substitution: Substitution = { _ in true }) {
        switch command {
        case .simple(let simple):
            body(simple)
            for assignment in simple.assignments {
                visit(assignment.expansions, body, substitution: substitution)
                visit(assignment.value.parts, body, substitution: substitution)
                for word in assignment.array ?? [] {
                    visit(word.parts, body, substitution: substitution)
                }
            }
            for word in simple.words {
                visit(word.parts, body, substitution: substitution)
            }
            visit(simple.redirects, body, substitution: substitution)
        case .subshell(let script, let bounds), .group(let script, let bounds), .function(_, let script, let bounds):
            visit(script, body, substitution: substitution)
            visit(bounds.redirects, body, substitution: substitution)
        case .compound(_, let words, let parts, let bounds):
            for word in words {
                visit(word.parts, body, substitution: substitution)
            }
            for part in parts {
                visit(part, body, substitution: substitution)
            }
            visit(bounds.redirects, body, substitution: substitution)
        }
    }

    static func visit(_ redirects: [Redirect], _ body: (SimpleCommand) -> Void, substitution: Substitution = { _ in true }) {
        for redirect in redirects {
            visit(redirect.target?.parts ?? [], body, substitution: substitution)
            visit(redirect.heredoc?.parts ?? [], body, substitution: substitution)
        }
    }

    static func visit(_ parts: [WordPart], _ body: (SimpleCommand) -> Void, substitution: Substitution = { _ in true }) {
        for part in parts {
            switch part {
            case .doubleQuoted(let inner):
                visit(inner, body, substitution: substitution)
            case .parameter(let parameter):
                visit(parameter.expansions, body, substitution: substitution)
                visit(parameter.operand, body, substitution: substitution)
            case .arithmetic(_, let expansions):
                visit(expansions, body, substitution: substitution)
            case .commandSubstitution(let script, _), .processSubstitution(let script, _):
                if substitution(script) { visit(script, body, substitution: substitution) }
            case .brace(let alternatives):
                for alternative in alternatives {
                    visit(alternative, body, substitution: substitution)
                }
            case .literal, .singleQuoted, .escaped, .lineContinuation, .ansiC, .glob, .tilde:
                break
            }
        }
    }

    /// Applies `body` to every redirect in the tree, nested ones included.
    static func rewriteRedirects(in script: inout Script, _ body: (inout Redirect) -> Void) {
        for list in script.lists.indices {
            rewrite(&script.lists[list].first, body)
            for link in script.lists[list].rest.indices {
                rewrite(&script.lists[list].rest[link].pipeline, body)
            }
        }
    }

    static func rewrite(_ pipeline: inout Pipeline, _ body: (inout Redirect) -> Void) {
        for index in pipeline.commands.indices {
            rewrite(&pipeline.commands[index], body)
        }
    }

    static func rewrite(_ command: inout Command, _ body: (inout Redirect) -> Void) {
        switch command {
        case .simple(var simple):
            for index in simple.assignments.indices {
                rewrite(&simple.assignments[index].expansions, body)
                rewrite(&simple.assignments[index].value.parts, body)
                if var array = simple.assignments[index].array {
                    for word in array.indices {
                        rewrite(&array[word].parts, body)
                    }
                    simple.assignments[index].array = array
                }
            }
            for index in simple.words.indices {
                rewrite(&simple.words[index].parts, body)
            }
            rewrite(&simple.redirects, body)
            command = .simple(simple)
        case .subshell(var script, var bounds):
            rewriteRedirects(in: &script, body)
            rewrite(&bounds.redirects, body)
            command = .subshell(script, bounds)
        case .group(var script, var bounds):
            rewriteRedirects(in: &script, body)
            rewrite(&bounds.redirects, body)
            command = .group(script, bounds)
        case .function(let name, var script, var bounds):
            rewriteRedirects(in: &script, body)
            rewrite(&bounds.redirects, body)
            command = .function(name: name, body: script, bounds)
        case .compound(let keyword, var words, var parts, var bounds):
            for index in words.indices {
                rewrite(&words[index].parts, body)
            }
            for index in parts.indices {
                rewriteRedirects(in: &parts[index], body)
            }
            rewrite(&bounds.redirects, body)
            command = .compound(keyword: keyword, words: words, parts: parts, bounds)
        }
    }

    static func rewrite(_ redirects: inout [Redirect], _ body: (inout Redirect) -> Void) {
        for index in redirects.indices {
            if var target = redirects[index].target {
                rewrite(&target.parts, body)
                redirects[index].target = target
            }
            body(&redirects[index])
            if var heredoc = redirects[index].heredoc {
                rewrite(&heredoc.parts, body)
                redirects[index].heredoc = heredoc
            }
        }
    }

    static func rewrite(_ parts: inout [WordPart], _ body: (inout Redirect) -> Void) {
        for index in parts.indices {
            switch parts[index] {
            case .doubleQuoted(var inner):
                rewrite(&inner, body)
                parts[index] = .doubleQuoted(inner)
            case .parameter(var parameter):
                rewrite(&parameter.expansions, body)
                rewrite(&parameter.operand, body)
                parts[index] = .parameter(parameter)
            case .arithmetic(let expression, var expansions):
                rewrite(&expansions, body)
                parts[index] = .arithmetic(expression, expansions: expansions)
            case .commandSubstitution(var script, let backtick):
                rewriteRedirects(in: &script, body)
                parts[index] = .commandSubstitution(script, backtick: backtick)
            case .processSubstitution(var script, let out):
                rewriteRedirects(in: &script, body)
                parts[index] = .processSubstitution(script, out: out)
            case .brace(var alternatives):
                for alternative in alternatives.indices {
                    rewrite(&alternatives[alternative], body)
                }
                parts[index] = .brace(alternatives)
            case .literal, .singleQuoted, .escaped, .lineContinuation, .ansiC, .glob, .tilde:
                break
            }
        }
    }
}
