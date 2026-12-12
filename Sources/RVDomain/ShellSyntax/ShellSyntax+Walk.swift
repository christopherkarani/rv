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
}

extension ShellSyntax {
    static func visit(_ script: Script, _ body: (SimpleCommand) -> Void) {
        for list in script.lists {
            for pipeline in list.pipelines {
                for command in pipeline.commands {
                    visit(command, body)
                }
            }
        }
    }

    static func visit(_ command: Command, _ body: (SimpleCommand) -> Void) {
        switch command {
        case .simple(let simple):
            body(simple)
            for assignment in simple.assignments {
                visit(assignment.expansions, body)
                visit(assignment.value.parts, body)
                for word in assignment.array ?? [] {
                    visit(word.parts, body)
                }
            }
            for word in simple.words {
                visit(word.parts, body)
            }
            visit(simple.redirects, body)
        case .subshell(let script, let bounds), .group(let script, let bounds), .function(_, let script, let bounds):
            visit(script, body)
            visit(bounds.redirects, body)
        case .compound(_, let words, let parts, let bounds):
            for word in words {
                visit(word.parts, body)
            }
            for part in parts {
                visit(part, body)
            }
            visit(bounds.redirects, body)
        }
    }

    static func visit(_ redirects: [Redirect], _ body: (SimpleCommand) -> Void) {
        for redirect in redirects {
            visit(redirect.target?.parts ?? [], body)
            visit(redirect.heredoc?.parts ?? [], body)
        }
    }

    static func visit(_ parts: [WordPart], _ body: (SimpleCommand) -> Void) {
        for part in parts {
            switch part {
            case .doubleQuoted(let inner):
                visit(inner, body)
            case .parameter(let parameter):
                visit(parameter.expansions, body)
                visit(parameter.operand, body)
            case .arithmetic(_, let expansions):
                visit(expansions, body)
            case .commandSubstitution(let script, _), .processSubstitution(let script, _):
                visit(script, body)
            case .brace(let alternatives):
                for alternative in alternatives {
                    visit(alternative, body)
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
