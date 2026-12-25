import Foundation
@testable import RVDomain
@testable import RVEngine

/// The engine's hot text functions as they were before they were made
/// cheap, copied unchanged but for access. `LeafEquivalenceTests` holds the ones in use to
/// the same answers. A change of behaviour changes both.
enum LeafReference {
    static func placeBody(
        in text: String,
        from bodyStart: String.Index,
        delimiter: String,
        stripTabs: Bool
    ) -> Range<String.Index>? {
        let scalars = text.unicodeScalars
        var lineStart = bodyStart
        var terminatorStart: String.Index?
        while lineStart < scalars.endIndex {
            let lineEnd = scalars[lineStart...].firstIndex(of: "\n") ?? scalars.endIndex
            let line = String(String.UnicodeScalarView(scalars[lineStart..<lineEnd]))
            let compared = stripTabs ? String(line.drop(while: { $0 == "\t" })) : line
            if compared == delimiter {
                terminatorStart = lineStart
                break
            }
            // `EOF\r` ends the body for a shell that drops CRs, not for bash.
            if compared.replacingOccurrences(of: "\r", with: "") == delimiter { return nil }
            guard lineEnd < scalars.endIndex else { break }
            lineStart = scalars.index(after: lineEnd)
        }
        guard let terminatorStart else { return nil }
        let raw = scalars[bodyStart..<terminatorStart]
        guard let first = raw.firstIndex(where: { $0.properties.isWhitespace == false }),
            let last = raw.lastIndex(where: { $0.properties.isWhitespace == false })
        else { return nil }
        let end = scalars.index(after: last)
        guard first.samePosition(in: text) != nil, end.samePosition(in: text) != nil else { return nil }
        return first..<end
    }

    static func heredocBody(_ rest: String, delimiter: String, stripTabs: Bool) -> String {
        var lines: [String] = []
        var remaining = rest[...]
        while remaining.isEmpty == false {
            let line: Substring
            if let newline = remaining.firstIndex(of: "\n") {
                line = remaining[..<newline]
                remaining = remaining[remaining.index(after: newline)...]
            } else {
                line = remaining
                remaining = remaining[remaining.endIndex...]
            }
            let compared = stripTabs ? String(line.drop(while: { $0 == "\t" })) : String(line)
            if compared == delimiter {
                break
            }
            lines.append(String(line))
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    }

    static func braceExpanded(_ word: String) -> [String]? {
        var results = [word]
        var rounds = 0
        while let target = results.firstIndex(where: { expandableGroup($0) != nil }) {
            rounds += 1
            guard rounds <= 64, let group = expandableGroup(results[target]) else { return nil }
            let text = Array(results[target])
            let prefix = String(text[..<group.open])
            let suffix = String(text[(group.close + 1)...])
            results.remove(at: target)
            results.insert(contentsOf: group.alternatives.map { prefix + $0 + suffix }, at: target)
            if results.count > 64 { return nil }
        }
        return results
    }

    static func expandableGroup(_ word: String) -> (open: Int, close: Int, alternatives: [String])? {
        let chars = Array(word)
        var i = 0
        while i < chars.count {
            defer { i += 1 }
            guard chars[i] == "{", i == 0 || chars[i - 1] != "$" else { continue }
            var depth = 1
            var j = i + 1
            var commas: [Int] = []
            while j < chars.count, depth > 0 {
                if chars[j] == "{" { depth += 1 }
                else if chars[j] == "}" { depth -= 1 }
                else if chars[j] == ",", depth == 1 { commas.append(j) }
                j += 1
            }
            guard depth == 0, commas.isEmpty == false else { continue }
            var alternatives: [String] = []
            var start = i + 1
            for comma in commas + [j - 1] {
                alternatives.append(String(chars[start..<comma]))
                start = comma + 1
            }
            return (i, j - 1, alternatives)
        }
        return nil
    }

    static func nameAppearsOnlyAsUses(_ name: String, in raw: String, assignments: Int) -> Bool {
        let chars = Array(raw)
        let target = Array(name)
        var bare = 0
        var index = 0
        while index + target.count <= chars.count {
            let matches = Array(chars[index..<index + target.count]) == target
            let before: Character? = index > 0 ? chars[index - 1] : nil
            let after: Character? = index + target.count < chars.count ? chars[index + target.count] : nil
            if matches, after.map(isNameCharacter) != true {
                let plain = before == "$" && after.map { ":[(".contains($0) } != true
                let braced = before == "{" && index > 1 && chars[index - 2] == "$" && after == "}"
                if plain == false, braced == false { bare += 1 }
            }
            index += 1
        }
        return bare == assignments
    }

    static func substitute(_ name: String, with value: String, in text: String, asWords: Bool) -> String {
        let chars = Array(text)
        let target = Array(name)
        var out = ""
        var stack: [Character] = []  // `"` double quotes, `)` a `$(`, `p` a nested `(`, `` ` `` backticks
        var index = 0
        func matchesName(at start: Int) -> Bool {
            guard start + target.count <= chars.count, Array(chars[start..<start + target.count]) == target
            else { return false }
            let after = start + target.count
            return after == chars.count || isNameCharacter(chars[after]) == false
        }
        /// Whether what ends at `end` may be written over.
        func isWritten(to end: Int) -> Bool {
            guard asWords else { return true }
            let edges: (Character) -> Bool = { $0.isWhitespace || ";|&()".contains($0) }
            return stack.last != "\"" && (out.last.map(edges) ?? true) && (end == chars.count || edges(chars[end]))
        }
        while index < chars.count {
            let current = chars[index]
            let inDouble = stack.last == "\""
            if current == "\\" {
                out.append(current)
                if index + 1 < chars.count { out.append(chars[index + 1]) }
                index += 2
                continue
            }
            if current == "'", inDouble == false {
                var end = index + 1
                while end < chars.count, chars[end] != "'" { end += 1 }
                out += String(chars[index..<min(end + 1, chars.count)])
                index = end + 1
                continue
            }
            if current == "$", index + 1 < chars.count {
                let next = chars[index + 1]
                if next == "(" {
                    stack.append(")")
                    out += "$("
                    index += 2
                    continue
                }
                if next == "{", index + 2 + target.count < chars.count, matchesName(at: index + 2),
                   chars[index + 2 + target.count] == "}", isWritten(to: index + 3 + target.count)
                {
                    out += value
                    index += 3 + target.count
                    continue
                }
                if matchesName(at: index + 1), isWritten(to: index + 1 + target.count) {
                    out += value
                    index += 1 + target.count
                    continue
                }
            }
            switch current {
            case "\"":
                if inDouble { stack.removeLast() } else { stack.append("\"") }
            case "`":
                if stack.last == "`" { stack.removeLast() } else { stack.append("`") }
            case "(" where inDouble == false && (stack.last == ")" || stack.last == "p"):
                stack.append("p")
            case ")" where inDouble == false && (stack.last == ")" || stack.last == "p"):
                stack.removeLast()
            default:
                break
            }
            out.append(current)
            index += 1
        }
        return out
    }

    static func containsUnquoted(_ raw: String, _ needles: [String]) -> Bool {
        let chars = Array(raw)
        var quote: Character?
        var index = 0
        while index < chars.count {
            let current = chars[index]
            if current == "\\", quote != "'" { index += 2; continue }
            if let open = quote {
                if current == open { quote = nil }
                index += 1
                continue
            }
            if current == "'" || current == "\"" {
                quote = current
                index += 1
                continue
            }
            for needle in needles where chars[index...].starts(with: Array(needle)) { return true }
            index += 1
        }
        return false
    }

    static func blankingMetadataSegments(
        _ segments: [String], in view: String, includeMetadata: Bool
    ) -> String {
        guard includeMetadata == false else { return view }
        var blanked = view
        for segment in segments {
            let words = SecretPathGuard.droppingListingWrapper(ShellPipeline.tokenize(segment))
            guard let head = words.first, head.wasQuoted == false,
                  let range = SecretPathGuard.boundedRange(of: segment, in: blanked),
                  // Its names piped on (`ls ~/.config/rv/* | xargs cat`) may be
                  // opened, unless a text filter only prints them (`| head`).
                  SecretPathGuard.pipesOnlyToTextFilter(blanked[range.upperBound...])
            else { continue }
            guard ["ls", "test", "stat"].contains(basename(head.lexeme).lowercased()) else { continue }
            blanked.replaceSubrange(range, with: String(repeating: " ", count: blanked[range].count))
        }
        return blanked
    }

    static func blankingReadableRVLogs(
        _ segments: [String], in view: String, atTop: SecretPathGuard.TopLevelSegments = .none
    ) -> String {
        var blanked = view
        for segment in segments {
            let words = ShellPipeline.tokenize(segment)
            guard let head = words.first, head.wasQuoted == false, SecretPathGuard.logReaders.contains(head.lexeme),
                  segment.replacingOccurrences(of: "2>/dev/null", with: "").replacingOccurrences(of: "2>&1", with: "")
                      .contains(where: { "`()<>".contains($0) }) == false,
                  let range = SecretPathGuard.boundedRange(of: segment, in: blanked),
                  SecretPathGuard.standsOutsideSubstitution(blanked[..<range.lowerBound]) || atTop.begins(segment),
                  SecretPathGuard.pipesOnlyToTextFilter(blanked[range.upperBound...]),
                  SecretPathGuard.writesNoOutput(blanked[range.lowerBound...])
            else { continue }
            // jq loads modules from its library path (`-L ~/.config`,
            // `import "rv/mcp" as $m`): any library word keeps the segment.
            if head.lexeme == "jq", words.contains(where: { word in
                word.lexeme.hasPrefix("-L") || word.lexeme.hasPrefix("--library-path")
                    || word.lexeme.contains("import") || word.lexeme.contains("include")
            }) { continue }
            let named = words.dropFirst().map(\.lexeme).filter { $0.contains(".config/rv") }
            guard named.isEmpty == false, named.allSatisfy(SecretPathGuard.isReadableRVLog) else { continue }
            var inSegment = String(blanked[range])
            for word in named {
                guard let found = SecretPathGuard.boundedRange(of: word, in: inSegment) else { continue }
                inSegment.replaceSubrange(found, with: String(repeating: " ", count: inSegment[found].count))
            }
            blanked.replaceSubrange(range, with: inSegment)
        }
        return blanked
    }

    static func droppingRVRun(_ text: String) -> String? {
        guard text.contains("run") else { return nil }
        var before = ""
        var keep = false
        let dropped = mapTopLevelPieces(text) { piece in
            defer { before += piece + "\n" }
            // Earlier work may make `rv`, or CMD, another program (a PATH
            // change, an alias, `git() { …; }`), and the lines after a
            // heredoc's are its body, not commands.
            keep = keep || rvHeadIsTrusted(before) == false || EngineRegex(#"\(\s*\)|<<"#).isMatched(in: before, whenBroken: true)
            return keep ? piece : ShellPipeline.rvRunStarts(piece) ?? piece
        }
        return dropped == text ? nil : dropped
    }

    static func tokenPrefixesRedacted(_ text: String) -> String {
        let characters = Array(text)
        var output = ""
        var index = 0
        func isTokenCharacter(_ character: Character) -> Bool {
            character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
        }
        while index < characters.count {
            let atBoundary = index == 0 || isTokenCharacter(characters[index - 1]) == false
            if atBoundary, let end = CommandLineRedaction.tokenPrefixes.lazy.compactMap({ entry -> Int? in
                let prefix = Array(entry.prefix)
                guard characters.count - index >= prefix.count,
                      Array(characters[index..<index + prefix.count]) == prefix else { return nil }
                var end = index + prefix.count
                while end < characters.count, entry.allows(characters[end]) { end += 1 }
                return entry.accepts(characters[(index + prefix.count)..<end]) ? end : nil
            }).first {
                output += CommandLineRedaction.placeholder
                index = end
                continue
            }
            output.append(characters[index])
            index += 1
        }
        return output
    }
}
