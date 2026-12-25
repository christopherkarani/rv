import Foundation
import RVDomain

public enum Normalize {
    public static let maxWrapperIterations = 32

    public static func matchingView(of command: String) -> MatchingView {
        recentMatchingViews.remembered(command, ShellPipeline.matchingView(of:))
    }

    /// Returns the matching view of `command`.
    public static func matchingView(of command: ShellCommand) -> MatchingView {
        matchingView(of: command.rawValue)
    }

    /// The matching view with the operands of search and data-reading
    /// commands left visible, for the secret-path guard alone: a quoted
    /// `grep "k" ".env"` operand is masked out of the matching view.
    /// Never a grant key; it can carry pattern text the matching view hides.
    public static func secretScanView(of command: ShellCommand) -> MatchingView {
        ShellPipeline.secretScanView(of: command.rawValue)
    }

    /// Exact lexemes masking replaced while producing the matching view.
    /// M-07: mint and spend digest these (never store or transmit them).
    public static func maskedSegments(of command: String) -> [String] {
        ShellPipeline.maskedSegments(of: command)
    }

    /// Returns the masked segments of `command`.
    public static func maskedSegments(of command: ShellCommand) -> [String] {
        maskedSegments(of: command.rawValue)
    }
}

/// True when `word` contains an executing substitution.
func carriesSubstitution(_ word: String) -> Bool {
    word.contains("$(") || word.contains("`")
}

let assignmentNameStart = Set("_abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
let assignmentNameChars = Set("_abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")


func applyRoleAwareQuotes(_ text: String) -> String {
    let tokens = ShellPipeline.tokenize(text)
    guard !tokens.isEmpty else { return text }
    return applyRoleAwareQuotes(tokens: tokens)
}

/// Role-aware masking over pipeline tokens. Both overloads run over
/// `ShellPipeline.tokenize` output.
func applyRoleAwareQuotes(tokens: [ShellPipeline.Token]) -> String {
    applyRoleAwareQuotesDetailed(tokens: tokens).view
}

/// Masking plus the exact lexemes masking replaced, in token order.
/// M-07: grants bind a digest of these segments so same-view commands with
/// different hidden payloads do not share authority. Every site that
/// overwrites a lexeme with a mask MUST append the pre-mask lexeme here;
/// ANSI-C surfacing is revealing, not masking, and records nothing.
///
/// `revealSearchOperands` keeps the operands of search and data-reading
/// commands (`grep "x" ".env"`, `jq . .env`) visible. Only the secret-path
/// guard reads that view: masking hides pattern text from the packs, but a
/// masked file operand is a secret read the guard would never see.
///
/// `wholeCommand` is the text before any `NAME=value` prefix was cut:
/// what `rvHeadIsTrusted` reads to decide a bare `rv` is rv.
func applyRoleAwareQuotesDetailed(
    tokens: [ShellPipeline.Token], revealSearchOperands: Bool = false, wholeCommand: String? = nil
) -> (view: String, masked: [String], hidesSeparator: Bool) {
    var tokens = tokens
    guard !tokens.isEmpty else { return ("", [], false) }
    var masked: [String] = []
    // The view is the grant key, so its bytes stay as they always were; a
    // separator it lost is told to the resolved spelling instead.
    var hidesSeparator = false
    var ranOn = false
    var commandBase: String?
    var gitSubcommand: String?
    var pendingGitGlobalArg = false
    var pendingDataFlag = false
    var gitGrepPatternPending = false
    var gitConfigValuePending = false
    var pendingGitConfigArg = false
    var wrapperSeek = WrapperSeek.none
    var pendingInterpreterPayload = false
    // P10e9: sed's positional script (first operand unless `-e`/`-f` gave it)
    // masks like a grep pattern; file operands stay visible for the parser.
    var sedScriptPending = false
    // `rv test|why|explain CMD`: rv only reads CMD, so its words are data
    // like echo's (`rvReadsCommand`). Only a head spelled out counts
    // (`isRVNamedHead`): a dynamic one (`$B/rv`) may be any program.
    var rvSubcommandPending = false
    var rvReadsCommand = false
    let unquotedDataMaskSafe = tokens.contains { tokenHasShellMeta($0.lexeme) } == false
    let rvHeadText = wholeCommand ?? tokens.map(\.lexeme).joined(separator: " ")
    // Pack fix 4 applies only to a command with no carrier
    // (`RVFolderReadGate.relaxation`): rv's verdict text then reaches no
    // shell. A bare `rv` counts as in build 35; the heads added since
    // (`isRVNamedHead`: rv-cli, a repo build, `$RV`) only where the gate
    // passes as well.
    let rvRelaxation = RVFolderReadGate.relaxation(rvHeadText)
    let rvHeadsTrusted = rvRelaxation != .none && rvHeadIsTrusted(wholeCommand ?? "")
        && rvHeadIsTrusted(tokens.map(\.lexeme).joined(separator: " "))
    let rvVerdictHead: (String) -> Bool = { head in
        rvRelaxation == .all ? isRVNamedHead(head, in: rvHeadText) : isLiteralRVHead(head)
    }

    // The tokenizer splits on blanks only, so a separator glued to a word
    // (`cd /x; grep 'a|b' f`, `ls|grep 'p'`) never reaches the separator
    // arm below. The glued form must read like the spaced one: the next
    // command starts fresh, or its data (a grep pattern) stays unmasked.
    func resetCommandState() {
        ranOn = false
        commandBase = nil
        gitSubcommand = nil
        pendingGitGlobalArg = false
        pendingDataFlag = false
        gitGrepPatternPending = false
        gitConfigValuePending = false
        pendingGitConfigArg = false
        wrapperSeek = .none
        sedScriptPending = false
        rvSubcommandPending = false
        rvReadsCommand = false
    }

    for index in tokens.indices {
        let maskedBefore = masked.count
        let isStructural = tokens[index].isRedirectStructural
        // `"done";` masked down to its `;`: nothing after it is hidden.
        var keptSeparator = false
        defer { if (isStructural && keptSeparator == false) || ranOn, masked.count > maskedBefore { hidesSeparator = true } }
        // These end a command too, but the arms below read on past them.
        if tokens[index].wasQuoted == false, ["&", "|&", ";;"].contains(tokens[index].lexeme) { ranOn = true }
        // A lone `;` at the end of a quoted word is read below; any other
        // separator glued to one is not.
        if isStructural, pendingInterpreterPayload || tokens[index].wasQuoted {
            let word = tokens[index].lexeme
            let rest = pendingInterpreterPayload || word.hasSuffix(";") == false ? word[...] : word.dropLast()
            if rest.contains(where: { ";|&".contains($0) }) { hidesSeparator = true }
        }
        if index > tokens.startIndex, endsWithGluedSeparator(tokens[index - 1]) {
            resetCommandState()
        }
        if let head = commandGluedAfterSeparator(tokens[index]) {
            resetCommandState()
            switch consumeWrapper(decoded: head, seek: &wrapperSeek) {
            case .some(let wrapped): commandBase = wrapped
            case nil: commandBase = basename(head)
            }
            sedScriptPending = (commandBase == "sed")
            rvSubcommandPending = rvHeadsTrusted && rvVerdictHead(head)
            continue
        }
        if tokens[index].wasAnsiC,
           let surfaced = surfacedAnsiC(
               tokens[index],
               commandBase: commandBase,
               gitSubcommand: gitSubcommand,
               pendingDataFlag: pendingDataFlag,
               gitGrepPatternPending: gitGrepPatternPending,
               pendingInterpreterPayload: pendingInterpreterPayload,
               isOnlyToken: tokens.count == 1
           )
        {
            tokens[index].lexeme = surfaced
        }
        let token = tokens[index]
        let decoded = token.lexeme

        // `exec -a "x y" cmd`: the quoted value is argv0's display name, pure
        // data. Left as spaces it would split into words and the head
        // stripper would take the tail for the command (`y cmd`).
        if token.wasQuoted, token.containsInlineCode == false, index >= 2,
           tokens[index - 1].lexeme == "-a", tokens[index - 2].lexeme == "exec",
           decoded.contains(where: \.isWhitespace)
        {
            masked.append(decoded)
            tokens[index].lexeme = String(repeating: "_", count: max(decoded.count, 1))
            continue
        }

        if pendingInterpreterPayload {
            if token.wasQuoted, token.containsInlineCode == false {
                masked.append(decoded)
                tokens[index].lexeme = " "
            }
            pendingInterpreterPayload = false
            pendingDataFlag = false
            continue
        }

        if isShellSeparator(decoded) {
            ranOn = false
            commandBase = nil
            gitSubcommand = nil
            pendingGitGlobalArg = false
            pendingDataFlag = false
            gitGrepPatternPending = false
            gitConfigValuePending = false
            pendingGitConfigArg = false
            wrapperSeek = .none
            sedScriptPending = false
            rvSubcommandPending = false
            rvReadsCommand = false
            continue
        }

        if commandBase == nil {
            if let next = consumeWrapper(decoded: decoded, seek: &wrapperSeek) {
                if let command = next {
                    commandBase = command
                    sedScriptPending = (command == "sed")
                    rvSubcommandPending = rvHeadsTrusted && rvVerdictHead(decoded)
                }
                continue
            }
            commandBase = basename(decoded)
            sedScriptPending = (commandBase == "sed")
            rvSubcommandPending = rvHeadsTrusted && rvVerdictHead(decoded)
            continue
        }

        if rvSubcommandPending {
            // rv's first word picks the subcommand; a flag before it, or a
            // quoted or substituted word, ends the seek with nothing masked.
            rvSubcommandPending = false
            if tokens[index].wasQuoted == false, tokens[index].containsInlineCode == false,
               decoded.hasPrefix("-") == false
            {
                rvReadsCommand = isRVCommandReadingSubcommand(decoded)
                continue
            }
        }

        if commandBase == "git", gitSubcommand == nil {
            if pendingGitGlobalArg {
                pendingGitGlobalArg = false
                continue
            }
            if isGitGlobalValueFlag(decoded) {
                pendingGitGlobalArg = true
                continue
            }
            if isGitGlobalAttachedFlag(decoded) {
                continue
            }
            if decoded.hasPrefix("-") == false {
                gitSubcommand = decoded
                gitGrepPatternPending = decoded == "grep"
                gitConfigValuePending = false
                continue
            }
        }

        if let commandBase, isInterpreterExecutable(commandBase) {
            if isInterpreterProgramFlag(command: commandBase, flag: decoded) {
                pendingInterpreterPayload = true
                continue
            }
            if let attached = maskAttachedInterpreterProgram(command: commandBase, decoded: decoded),
               token.containsInlineCode == false
            {
                masked.append(decoded)
                tokens[index].lexeme = attached
                continue
            }
        }

        if token.containsInlineCode {
            pendingDataFlag = false
            if commandBase == "sed" {
                sedScriptPending = false
            }
            continue
        }

        if let attachedValue = maskAttachedDataValue(
            command: commandBase,
            gitSubcommand: gitSubcommand,
            decoded: decoded
        ) {
            masked.append(decoded)
            tokens[index].lexeme = attachedValue
            pendingDataFlag = false
            if commandBase == "sed" {
                sedScriptPending = false
            }
            continue
        }

        if decoded.hasPrefix("-") {
            if gitSubcommand == "grep", decoded == "--" || givesGitGrepPattern(decoded) {
                gitGrepPatternPending = false
                continue
            }
            if gitSubcommand == "config", isGitConfigValueFlag(decoded) {
                pendingGitConfigArg = true
                continue
            }
            if isDataConsumingFlag(
                command: commandBase,
                gitSubcommand: gitSubcommand,
                flag: decoded
            ) {
                pendingDataFlag = true
                if gitSubcommand == "grep" {
                    gitGrepPatternPending = false
                }
                if commandBase == "sed" {
                    sedScriptPending = false
                }
            }
            continue
        }

        if pendingGitConfigArg {
            pendingGitConfigArg = false
            continue
        }

        if gitSubcommand == "config" {
            if token.containsInlineCode == false, let assignment = maskGitConfigAssignment(decoded) {
                masked.append(decoded)
                tokens[index].lexeme = assignment
                gitConfigValuePending = false
                pendingDataFlag = false
                continue
            }
            if gitConfigValuePending, token.containsInlineCode == false {
                masked.append(decoded)
                tokens[index].lexeme = String(repeating: " ", count: max(decoded.count, 1))
                gitConfigValuePending = false
                pendingDataFlag = false
                continue
            }
            gitConfigValuePending = true
            pendingDataFlag = false
            continue
        }

        let revealed = revealSearchOperands && revealsFileOperands(commandBase)
        // A revealed quoted word stays one word: `grep "load .env" docs` must
        // not read as a `.env` operand, and `grep "" .env` keeps its pattern.
        // `grep -E "a|b"; done`: a revealed word with its `;` glued on stays
        // one word too, and keeps the `;` that ends its command.
        let revealedGlued = token.wasQuoted && endsWithGluedSeparator(token)
        if revealed, token.wasQuoted, token.containsInlineCode == false,
           token.isRedirectStructural == false || revealedGlued
        {
            let data = revealedGlued ? String(decoded.dropLast()) : decoded
            // A backslash inside the word is kept: `find -name '\.env'` and
            // `.en\v` mean `.env` once the guard unescapes them. A trailing one
            // would escape the following separator and merge words: flatten it.
            let keepsBackslash = data.hasSuffix("\\") == false
            tokens[index].lexeme = (data.isEmpty
                ? "\"\""
                : String(data.map {
                    ($0 == "\\" && keepsBackslash) ? $0
                        : ($0.isWhitespace || ";|&<>()\"'\\".contains($0) ? "_" : $0)
                })) + (revealedGlued ? ";" : "")
        }

        if unquotedDataMaskSafe,
           revealed == false,
           isAllArgsData(commandBase) || rvReadsCommand,
           token.containsInlineCode == false,
           token.isRedirectStructural == false
        {
            masked.append(decoded)
            tokens[index].lexeme = String(repeating: " ", count: max(decoded.count, 1))
            pendingDataFlag = false
            gitGrepPatternPending = false
            continue
        }

        // `rv why "x"; ls`: a quoted word with its separator glued on masks
        // as the spaced form (`rv why "x" ; ls`) does, keeping the `;`.
        let gluedSeparator = token.wasQuoted && endsWithGluedSeparator(token)
        if token.wasQuoted,
           revealed == false,
           token.isRedirectStructural == false || gluedSeparator,
           shouldMaskQuotedData(
               command: commandBase,
               gitSubcommand: gitSubcommand,
               pendingDataFlag: pendingDataFlag || rvReadsCommand,
               gitGrepPatternPending: gitGrepPatternPending,
               sedScriptPending: sedScriptPending
           )
        {
            // Only sed scripts and `-e`/`-f` values mask under sed (files
            // never do): they survive as `""` placeholders so the parser
            // still sees the script position. Spaces would collapse and
            // shift `sed -i "script" file` into `sed -i file` (no files).
            let kept = gluedSeparator ? ";" : ""
            let data = gluedSeparator ? String(decoded.dropLast()) : decoded
            masked.append(data)
            keptSeparator = gluedSeparator && data.contains(where: { ";|&<>".contains($0) }) == false
            if commandBase == "sed" {
                tokens[index].lexeme = "\"\"" + kept
            } else {
                tokens[index].lexeme = String(repeating: " ", count: max(data.count, 1)) + kept
            }
            pendingDataFlag = false
            gitGrepPatternPending = false
            // An empty first operand is BSD `-i ""` (backup slot), not the
            // script: keep pending so the real script still masks.
            if commandBase == "sed", decoded.isEmpty == false {
                sedScriptPending = false
            }
            continue
        }

        // `stat -f '%SB -> %Sm'`, `date '+%H > %M'`: a format string kept
        // in the view must not read as a redirect or a separator. Only
        // heads that print their argument as text; a shell, interpreter,
        // awk or git (`--exec`) runs its quoted words.
        if token.wasQuoted, revealed == false, token.containsInlineCode == false,
           token.isRedirectStructural == false, let commandBase, inertFormatHeads.contains(commandBase),
           decoded.contains(where: { "<>|;&".contains($0) })
        {
            masked.append(decoded)
            tokens[index].lexeme = String(decoded.map { "<>|;&".contains($0) ? "_" : $0 })
        }

        pendingDataFlag = false
        gitGrepPatternPending = false
        // Redirect operators are shell structure, not the sed script.
        if commandBase == "sed", isRedirectOperator(decoded) == false {
            sedScriptPending = false
        }
    }
    // `'a\'; cmd`: the quotes are gone from the view, so a literal backslash
    // ending the quoted run would read as escaping the unquoted separator
    // glued to it. Double it so the separator still splits.
    for index in tokens.indices where tokens[index].wasQuoted && tokens[index].isRedirectStructural {
        tokens[index].lexeme = tokens[index].lexeme.replacingOccurrences(of: "\\", with: "\\\\")
    }
    return (joinTokenLexemes(tokens), masked, hidesSeparator)
}

/// Heads whose quoted words are only printed or matched as text: their
/// format strings may hold `>` or `|` without any redirect.
private let inertFormatHeads: Set<String> = ["stat", "date", "gdate", "gstat", "printf", "ls", "du", "df", "ps"]

private enum WrapperSeek {
    case none
    case sudoFlags
    case sudoFlagValue
    case envAssignments
    case envFlagValue
    case commandOpt
}

/// Returns `nil` when `decoded` is the real argv0. Otherwise returns the command
/// basename if this token settles argv0 (e.g. `command -v`), or `.some(nil)` if
/// the token is still a wrapper/flag/assignment.
///
/// A value-taking wrapper flag consumes the next word (`env -u echo rm …`,
/// `sudo -p echo mkfs …`): taking that value for argv0 masked the real
/// command's operands as data. Over-consuming only moves argv0 later, onto
/// a word that is not a data command, so the operands stay visible.
private func consumeWrapper(decoded: String, seek: inout WrapperSeek) -> String?? {
    switch seek {
    case .sudoFlagValue:
        seek = .sudoFlags
        return .some(nil)
    case .envFlagValue:
        seek = .envAssignments
        return .some(nil)
    case .sudoFlags:
        if decoded == "--" {
            return .some(nil)
        }
        if decoded.hasPrefix("-"), !decoded.hasPrefix("--") {
            if sudoFlagTakesValue(decoded) {
                seek = .sudoFlagValue
            }
            return .some(nil)
        }
        seek = .none
        return nil
    case .envAssignments:
        if decoded.hasPrefix("-") {
            switch envOptionShape(decoded) {
            case .valueNext, .splitString:
                seek = .envFlagValue
                return .some(nil)
            case .flag, .chdirAttached:
                return .some(nil)
            case .unknown:
                // Which word is argv0 is unknown: take the option itself,
                // which is no data command, so nothing after it is masked.
                seek = .none
                return nil
            }
        }
        if decoded.contains("=") {
            return .some(nil)
        }
        seek = .none
        return nil
    case .commandOpt:
        if decoded == "-v" || decoded == "-V" {
            seek = .none
            return .some("command")
        }
        if decoded.hasPrefix("-") {
            return .some(nil)
        }
        seek = .none
        return nil
    case .none:
        switch basename(decoded) {
        case "sudo":
            seek = .sudoFlags
            return .some(nil)
        case "env":
            seek = .envAssignments
            return .some(nil)
        case "command":
            seek = .commandOpt
            return .some(nil)
        default:
            return nil
        }
    }
}

private func isShellSeparator(_ token: String) -> Bool {
    token == "&&" || token == "||" || token == ";" || token == "|" || token == "\n"
}

/// A word that ends in an unquoted command separator glued to it (`x;`,
/// `x|`, `x&&`, `x&`): the next word starts a new command. Redirect
/// spellings that end the same way (`>|`, `>&`, `2>&`) are not separators.
/// A quoted word counts only for a trailing `;` the tokenizer marked as
/// structure (`"x";`): its other metacharacters may sit inside the quotes.
private func endsWithGluedSeparator(_ token: ShellPipeline.Token) -> Bool {
    guard token.isRedirectStructural, token.containsInlineCode == false else { return false }
    let word = token.lexeme
    if token.wasQuoted { return word.hasSuffix(";") }
    if word.hasSuffix(";") || word.hasSuffix("&&") || word.hasSuffix("||") { return word.count > 1 }
    guard let last = word.last, last == "|" || last == "&", word.count > 1 else { return false }
    let before = word[word.index(before: word.index(before: word.endIndex))]
    return before != ">" && before != "<" && before != "&"
}

/// The command word glued after an unquoted separator inside one word
/// (`x;grep`, `;grep`, `a&&b`), or nil when the word holds no such
/// separator before its end (`endsWithGluedSeparator`). Quoted words never split:
/// their separator may be data.
private func commandGluedAfterSeparator(_ token: ShellPipeline.Token) -> String? {
    guard token.isRedirectStructural, token.wasQuoted == false, token.containsInlineCode == false
    else { return nil }
    let chars = Array(token.lexeme)
    var cut: Int?
    var index = 0
    while index < chars.count {
        let current = chars[index]
        let previous: Character? = index > 0 ? chars[index - 1] : nil
        if current == "\\" { index += 2; continue }
        if current == ";" || (current == "|" && previous != ">")
            || (current == "&" && previous != ">" && previous != "<" && index + 1 < chars.count && chars[index + 1] != ">")
        {
            cut = index + 1
        }
        index += 1
    }
    guard let cut, cut < chars.count else { return nil }
    let rest = String(chars[cut...])
    // `2>&1`, `a>b`: a redirect follows, not a command word.
    if rest.first.map({ $0.isNumber || "<>&|;".contains($0) }) == true { return nil }
    return rest
}

/// Tokenizer is whitespace-only, so `echo ok; git reset --hard` is one
/// `ok;` token. Unquoted echo/tldr masking must not run on a line that
/// still has glued `;` / redirect / pipe metacharacters.
private func tokenHasShellMeta(_ decoded: String) -> Bool {
    decoded.contains(where: { ";|&<>()".contains($0) })
}

/// Matching-view surface for `$''` tokens. Tokenizer keeps `$` in `decoded` so
/// unwrap of `bash -c $'…'` stays limited.
private func surfacedAnsiC(
    _ token: ShellPipeline.Token,
    commandBase: String?,
    gitSubcommand: String?,
    pendingDataFlag: Bool,
    gitGrepPatternPending: Bool,
    pendingInterpreterPayload: Bool,
    isOnlyToken: Bool
) -> String? {
    guard token.wasAnsiC, let dollar = token.lexeme.lastIndex(of: "$") else { return nil }
    let prefix = String(token.lexeme[..<dollar])
    let inner = String(token.lexeme[token.lexeme.index(after: dollar)...])
    let candidate = prefix + decodeAnsiCEscapes(inner)
    if pendingInterpreterPayload { return nil }
    if shouldMaskQuotedData(
        command: commandBase,
        gitSubcommand: gitSubcommand,
        pendingDataFlag: pendingDataFlag,
        gitGrepPatternPending: gitGrepPatternPending
    ) {
        return nil
    }
    if commandBase == nil {
        if isOnlyToken { return candidate }
        if candidate.contains(where: { $0.isWhitespace }) { return nil }
        return candidate
    }
    if candidate.hasPrefix("-"), candidate.contains(where: { $0.isWhitespace }) == false {
        return candidate
    }
    return nil
}

private func decodeAnsiCEscapes(_ inner: String) -> String {
    var result = ""
    var index = inner.startIndex
    while index < inner.endIndex {
        let character = inner[index]
        if character != "\\" {
            result.append(character)
            index = inner.index(after: index)
            continue
        }
        let next = inner.index(after: index)
        guard next < inner.endIndex else {
            result.append("\\")
            break
        }
        let escape = inner[next]
        switch escape {
        case "a":
            result.append("\u{7}")
            index = inner.index(after: next)
        case "b":
            result.append("\u{8}")
            index = inner.index(after: next)
        case "e", "E":
            result.append("\u{1B}")
            index = inner.index(after: next)
        case "f":
            result.append("\u{C}")
            index = inner.index(after: next)
        case "n":
            result.append("\n")
            index = inner.index(after: next)
        case "r":
            result.append("\r")
            index = inner.index(after: next)
        case "t":
            result.append("\t")
            index = inner.index(after: next)
        case "v":
            result.append("\u{B}")
            index = inner.index(after: next)
        case "\\", "'", "\"", "?":
            result.append(escape)
            index = inner.index(after: next)
        case "x":
            var hex = ""
            var cursor = inner.index(after: next)
            while hex.count < 2, cursor < inner.endIndex, inner[cursor].isHexDigit {
                hex.append(inner[cursor])
                cursor = inner.index(after: cursor)
            }
            if hex.isEmpty {
                result.append("x")
                index = inner.index(after: next)
            } else if let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) {
                result.append(Character(scalar))
                index = cursor
            } else {
                index = cursor
            }
        case "0"..."7":
            var octal = String(escape)
            var cursor = inner.index(after: next)
            while octal.count < 3, cursor < inner.endIndex {
                let digit = inner[cursor]
                guard digit >= "0", digit <= "7" else { break }
                octal.append(digit)
                cursor = inner.index(after: cursor)
            }
            if let value = UInt32(octal, radix: 8), let scalar = Unicode.Scalar(value) {
                result.append(Character(scalar))
            }
            index = cursor
        default:
            result.append(escape)
            index = inner.index(after: next)
        }
    }
    return result
}

func firstWord(_ text: String) -> (word: String, rest: String) {
    let trimmed = text.trimmed(.whitespacesAndNewlines)
    guard let split = trimmed.firstIndex(where: { $0.isWhitespace }) else {
        return (trimmed, "")
    }
    let word = String(trimmed[..<split])
    let rest = trimmed[split...].trimmed(.whitespaces)
    return (word, rest)
}

func basename(_ token: String) -> String {
    if let slash = token.lastIndex(of: "/") {
        return String(token[token.index(after: slash)...])
    }
    return token
}

/// Pairwise backslash unescape for tool-head dispatch (`\X` → `X`, left
/// to right; a trailing lone backslash stays). The tokenizer preserves
/// backslashes in decoded words, so `c\url` would otherwise miss the
/// `curl` parse while the runtime executes curl (fail-open). Mapping a
/// quoted literal (`'c\url'`, runtime: not-found) onto the tool
/// over-claims (fail-closed), so unescape-then-match is sound for tool
/// recognition. Do NOT use for cwd tracking: a phantom track diverges
/// the model (see CdTracking builtinHead), where opaque heads poison.
func unescapeBackslashPairs(_ word: String) -> String {
    var out = ""
    out.reserveCapacity(word.count)
    var iterator = word.makeIterator()
    while let char = iterator.next() {
        if char == "\\", let next = iterator.next() {
            out.append(next)
        } else {
            out.append(char)
        }
    }
    return out
}

/// True when a command head carries glob or brace metacharacters that
/// could expand it into a different verb (`[c]url`, `{curl,}`). Exact
/// `[`/`[[` are the static test builtins and excluded. Braces need a
/// comma: lone `{` is group syntax and `{x}` is literal — neither
/// expands (`..` sequences yield only numbers/letters, never a verb).
/// Callers fail closed (analysis claims outside; the tracker also
/// poisons slashless backslash/substitution heads via its own rule).
func isGlobBraceHead(_ word: String) -> Bool {
    if word == "[" || word == "[[" { return false }
    if word.contains("*") || word.contains("?") || word.contains("[") { return true }
    return word.contains("{") && word.contains(",")
}

private func joinTokenLexemes(_ tokens: [ShellPipeline.Token]) -> String {
    var out = ""
    var lastWasNewline = true
    for token in tokens {
        if token.lexeme == "\n" {
            out.append("\n")
            lastWasNewline = true
            continue
        }
        if lastWasNewline == false {
            out.append(" ")
        }
        out.append(token.lexeme)
        lastWasNewline = false
    }
    return out
}

/// Matching views of the last few long texts (`RecentAnswers`).
private let recentMatchingViews = Locked(RecentAnswers<MatchingView>())
