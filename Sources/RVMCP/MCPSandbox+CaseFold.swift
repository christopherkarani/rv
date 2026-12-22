#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import Synchronization

extension MCPSandbox {
    /// `^/+(\./+)*` between components, letters as classes, so `/a/./b`,
    /// `/a//b`, and `/A/b` are the same path. `/tmp` and `/var` also match
    /// `/private/...` and the Data-volume spelling of that private path.
    /// `/opt`, `/private`, `/usr/local`, `/Volumes`, and `/Users` match the
    /// Data-volume firmlink. A quote in the path stays escaped and still
    /// fails the profile closed.
    static func seatbeltPathPattern(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.isEmpty == false else { return "^$" }
        var body = parts.map { caseFold($0) }.joined(separator: "/+(\\./+)*")
        let firm = "[Ss][Yy][Ss][Tt][Ee][Mm]/+(\\./+)*[Vv][Oo][Ll][Uu][Mm][Ee][Ss]/+(\\./+)*[Dd][Aa][Tt][Aa]/+(\\./+)*"
        let priv = "[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/+(\\./+)*"
        switch parts[0].lowercased() {
        case "tmp", "var":
            body = "(\(firm))?(\(priv))?" + body
        case "private", "opt", "volumes", "users":
            body = "(\(firm))?" + body
        case "usr":
            if parts.count > 1, parts[1].lowercased() == "local" {
                body = "(\(firm))?" + body
            }
        default:
            break
        }
        return "^/+(\\./+)*" + body + "(/+.*)?$"
    }

    /// Case-fold a path component. One-scalar folds become a class (`s` is
    /// `[Ssſ]`, `σ` includes final sigma). A fold of more than one scalar
    /// (`ß`/`ẞ` → `ss`, `ﬁ` → `fi`, `ﬅ`/`ﬆ` → `st`, `ﬀ` → `ff`, `İ` → `i`
    /// plus U+0307) is an alternation, so either spelling matches. U+017F
    /// stays optional beside each scalar (`fuſture-keys`). A quote is still
    /// escaped inside the atom.
    static func caseFold(_ component: String) -> String {
        var folded: [Unicode.Scalar] = []
        for scalar in component.unicodeScalars {
            folded.append(contentsOf: fullFoldScalars(scalar))
        }
        return caseFoldPattern(folded)
    }

    /// Unicode full casefold where Swift's per-scalar upper+lower is not.
    /// `ẞ`.uppercased().lowercased() is `ß`, not `ss`.
    private static func fullFoldScalars(_ scalar: Unicode.Scalar) -> [Unicode.Scalar] {
        if let override = fullFoldOverrides[scalar.value] { return override }
        let folded = Array(String(scalar).uppercased().lowercased().unicodeScalars)
        return folded.isEmpty ? [scalar] : folded
    }

    private static let fullFoldOverrides: [UInt32: [Unicode.Scalar]] = [
        0x00DF: Array("ss".unicodeScalars),
        0x1E9E: Array("ss".unicodeScalars),
        0x0130: Array("i\u{0307}".unicodeScalars),
        0xFB00: Array("ff".unicodeScalars),
        0xFB01: Array("fi".unicodeScalars),
        0xFB02: Array("fl".unicodeScalars),
        0xFB03: Array("ffi".unicodeScalars),
        0xFB04: Array("ffl".unicodeScalars),
        0xFB05: Array("st".unicodeScalars),
        0xFB06: Array("st".unicodeScalars),
    ]

    private struct FoldTables {
        var single: [UInt32: [Unicode.Scalar]]
        var multi: [String: [Unicode.Scalar]]
    }

    /// Scalars grouped by full casefold, through U+10FFFF. A non-BMP small
    /// letter and its capital are one class (`𐐨` includes `𐐀`), not a
    /// single hard-coded pair. Uncased non-BMP scalars fold to themselves
    /// and stay out of the table. Multi-scalar folds are not members of
    /// the one-scalar class.
    private static let foldTables: FoldTables = {
        var single: [UInt32: [Unicode.Scalar]] = [:]
        var multi: [String: [Unicode.Scalar]] = [:]
        for value in 0...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            if value > 0xFFFF, scalar.properties.isCased == false { continue }
            let folded = fullFoldScalars(scalar)
            if folded.count == 1, let key = folded.first {
                single[key.value, default: []].append(scalar)
            } else {
                multi[scalarString(folded), default: []].append(scalar)
            }
        }
        return FoldTables(single: single, multi: multi)
    }()

    private static func caseFoldPattern(_ folded: [Unicode.Scalar]) -> String {
        var memo: [Int: String] = [:]
        func emit(_ index: Int) -> String {
            if let stored = memo[index] { return stored }
            guard index < folded.count else {
                memo[index] = ""
                return ""
            }
            if let run = homogeneousRun(folded, from: index),
               let compact = repeatedScalarPattern(folded[index], count: run) {
                // `st` is only two scalars, so `ﬅ`/`ﬆ` starts on the last `s`
                // of a run. The compact `ss` pattern would otherwise hand the
                // following `t` to its own atom and drop the ligature.
                let stayed = compact + emit(index + run)
                let pattern: String
                if let bridge = leavingPairPattern(folded, at: index + run - 1),
                   let shorter = repeatedScalarPattern(folded[index], count: run - 1) {
                    let crossed = shorter + bridge + emit(index + run + 1)
                    pattern = "(" + stayed + "|" + crossed + ")"
                } else {
                    pattern = stayed
                }
                memo[index] = pattern
                return pattern
            }
            let one = foldAtom(folded[index]) + "\u{017F}?"
            var spans: [(length: Int, pattern: String)] = []
            let longest = min(3, folded.count - index)
            if longest >= 2 {
                for length in 2...longest {
                    let key = scalarString(Array(folded[index..<(index + length)]))
                    guard let forms = foldTables.multi[key], forms.isEmpty == false else { continue }
                    let body = forms.map { regexEscape(String($0)) }.joined(separator: "|")
                    spans.append((length, "(\(body))\u{017F}?"))
                }
            }
            if spans.isEmpty {
                let pattern = one + emit(index + 1)
                memo[index] = pattern
                return pattern
            }
            let clean = spans.filter { span in
                (1..<span.length).allSatisfy { multiSpan(folded, at: index + $0) == nil }
            }
            if clean.count == spans.count, Set(clean.map(\.length)).count == 1, let length = clean.first?.length {
                var short = ""
                for offset in 0..<length {
                    short += foldAtom(folded[index + offset]) + "\u{017F}?"
                }
                let choices = [short] + clean.map(\.pattern)
                let pattern = "(" + choices.joined(separator: "|") + ")" + emit(index + length)
                memo[index] = pattern
                return pattern
            }
            // Overlapping folds (`ff` beside `ffi`) keep every alternation.
            // The continuation is shared through `memo`; it is not dropped
            // once the text gets long.
            var choices = [one + emit(index + 1)]
            for span in spans {
                choices.append(span.pattern + emit(index + span.length))
            }
            let pattern = "(" + choices.joined(separator: "|") + ")"
            memo[index] = pattern
            return pattern
        }
        // emit(i) only reads later indices. Filling memo from the end keeps
        // the recursion one frame deep: a 255-scalar component recursing
        // index by index overflowed a 512 KiB task stack (SIGBUS).
        for index in stride(from: folded.count, through: 0, by: -1) { _ = emit(index) }
        return emit(0)
    }

    /// A run of one scalar whose only multi-scalar fold inside the run is
    /// that scalar repeated (`ss`, `ff`). A longer fold that leaves the run
    /// (`ffi`) stays on the mixed path so both spellings are still
    /// alternations. A length-2 fold that starts on the last copy (`st`)
    /// is bridged at the call site; it is not a reason to leave this path.
    private static func homogeneousRun(_ folded: [Unicode.Scalar], from index: Int) -> Int? {
        let scalar = folded[index]
        var end = index + 1
        while end < folded.count, folded[end] == scalar { end += 1 }
        let count = end - index
        guard count >= 2 else { return nil }
        let pair = scalarString([scalar, scalar])
        guard foldTables.multi[pair]?.isEmpty == false else { return nil }
        for start in index..<end {
            guard let span = multiSpan(folded, at: start), span.length > 2 else { continue }
            if folded[start + span.length - 1] != scalar { return nil }
        }
        return count
    }

    private static func multiSpan(_ folded: [Unicode.Scalar], at index: Int) -> (length: Int, pattern: String)? {
        let longest = min(3, folded.count - index)
        guard longest >= 2 else { return nil }
        for length in stride(from: longest, through: 2, by: -1) {
            let key = scalarString(Array(folded[index..<(index + length)]))
            guard let forms = foldTables.multi[key], forms.isEmpty == false else { continue }
            let body = forms.map { regexEscape(String($0)) }.joined(separator: "|")
            return (length, "(\(body))\u{017F}?")
        }
        return nil
    }

    /// A length-2 fold that consumes the last copy of a homogeneous run and
    /// the scalar after it (`s` + `t` → `ﬅ`/`ﬆ`). The run stays compact; this
    /// alternation keeps the ligature without copying the tail into every `ß`.
    private static func leavingPairPattern(_ folded: [Unicode.Scalar], at index: Int) -> String? {
        guard index + 1 < folded.count, folded[index] != folded[index + 1] else { return nil }
        let key = scalarString([folded[index], folded[index + 1]])
        guard let forms = foldTables.multi[key], forms.isEmpty == false else { return nil }
        let body = forms.map { regexEscape(String($0)) }.joined(separator: "|")
        return "(\(body))\u{017F}?"
    }

    /// Exactly `count` folded copies of `scalar`, including a weight-2
    /// spelling (`ß`/`ẞ` for `ss`) at any alignment. Seatbelt compiles POSIX
    /// ERE, which has no lookaheads — a `(?=…)` pattern compiles yet never
    /// matches, silently dropping the deny — so every token alignment is
    /// enumerated instead. No boundary assertion is needed: each alternative
    /// consumes exactly `count` weight and the surrounding pattern expects a
    /// different scalar (or the end) next. Runs too long to enumerate return
    /// nil and the caller falls back to the per-scalar alternations.
    private static func repeatedScalarPattern(_ scalar: Unicode.Scalar, count: Int) -> String? {
        guard count >= 1, count <= 8 else { return nil }
        let pair = scalarString([scalar, scalar])
        guard let forms = foldTables.multi[pair], forms.isEmpty == false else { return nil }
        let atom = "(" + foldAtom(scalar) + "\u{017F}?)"
        let wide = "(" + forms.map { regexEscape(String($0)) }.joined(separator: "|") + ")\u{017F}?"
        func sequences(_ remaining: Int) -> [String] {
            if remaining == 0 { return [""] }
            var out = sequences(remaining - 1).map { atom + $0 }
            if remaining >= 2 { out += sequences(remaining - 2).map { wide + $0 } }
            return out
        }
        return "(" + sequences(count).joined(separator: "|") + ")"
    }

    private static func foldAtom(_ scalar: Unicode.Scalar) -> String {
        let equivalents = foldTables.single[scalar.value] ?? [scalar]
        if equivalents.count > 1 {
            return "[" + characterClassBody(equivalents) + "]"
        }
        return regexEscape(String(scalar))
    }

    private static func scalarString(_ scalars: [Unicode.Scalar]) -> String {
        var text = ""
        for scalar in scalars { text.unicodeScalars.append(scalar) }
        return text
    }

    private static func characterClassBody(_ scalars: [Unicode.Scalar]) -> String {
        var body = ""
        for scalar in scalars {
            switch scalar {
            case "\\", "]", "^", "-":
                body += "\\"
                body.unicodeScalars.append(scalar)
            default:
                body.unicodeScalars.append(scalar)
            }
        }
        return body
    }

    static func regexEscape(_ path: String) -> String {
        var escaped = ""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\\", ".", "^", "$", "*", "+", "?", "(", ")", "[", "]", "{", "}", "|", "\"":
                escaped += "\\"
                escaped.unicodeScalars.append(scalar)
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }
}
