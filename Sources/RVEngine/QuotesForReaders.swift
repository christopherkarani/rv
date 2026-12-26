import RVDomain

/// `command` spelled so that readers pairing quotes without escapes or
/// comments (the frozen grant-key tokenizer, the pack view) see what the
/// shell runs. Two respellings, never both on one command:
///
/// - An escaped `\"` inside double quotes is written `"'"'"` (close, a
///   single-quoted `"`, reopen): the same word to the shell. Those readers
///   end the quote at `\"`, so `grep -E "a\"|b" f; grep unlink g` left
///   `|b" f; grep unlink g` bare and stopped on `unlink`.
///
/// - A quote inside a comment pairs, for those readers, with one on a
///   later line and hides the lines between (`echo hi # it's⏎rm -rf ~⏎#
///   it's` runs `rm -rf ~`). A shell with comments off (interactive zsh's
///   default, `shopt -u interactive_comments`) reads that quote as a quote,
///   though, so no single spelling is right for both. Both readings are
///   judged instead: the text with every quote inside a comment written as
///   `_`, a line break, then the text as written. Either one stopping stops.
///
/// The scan walks bytes. It leaves the text as written when it holds a
/// heredoc, a command or arithmetic substitution, backquotes, `${…}`,
/// `$'…'`, `((` or `[[` (a `#` there is not a comment, or sits in text the
/// scan cannot place), or when a quote never closes. For comments it also
/// leaves it when a backslash outside one escapes a line break (`\⏎` joins
/// lines, so a `#` after it can start a comment the scan does not see) or
/// a quote; the engine's second reading then takes the comments out, where the
/// parser puts them (`ShellPipeline.commentEdits`). Text with a `#` never
/// reaches the `\"` pass.
///
/// One exception for the `\"` pass: the whole lines before the first line
/// holding `<<` are respelled on their own (`grep -E "a\"|b" f⏎python3 -
/// <<'E'⏎…`) when they alone meet every rule above and end outside any
/// quote. The shell starts the next line in that same bare state, so the
/// lines from the heredoc on are left as written and read as before.
public func resolvingQuotesForReaders(_ command: ShellCommand) -> ShellCommand {
    let raw = command.rawValue
    let bytes = Array(raw.utf8)
    let hash = UInt8(ascii: "#"), backslash = UInt8(ascii: "\\")
    guard bytes.contains(hash) || bytes.contains(backslash) else { return command }
    guard unplaceable.allSatisfy({ raw.contains($0) == false }) else {
        return escapedQuotesBeforeHeredoc(raw).map(ShellCommand.init(rawValue:)) ?? command
    }
    if bytes.contains(hash) {
        guard let read = commentsQuietened(bytes) else { return command }
        return ShellCommand(rawValue: read + "\n" + raw)
    }
    return escapedQuotesRespelled(bytes).map(ShellCommand.init(rawValue:)) ?? command
}

/// Spellings that put a `#` or a quote where the byte scan cannot place it.
private let unplaceable = ["<<", "$(", "`", "${", "$'", "((", "[["]

/// The whole lines before the first line holding `<<`, `\"` respelled,
/// then the rest as written; nil when those lines hold a `#` or anything
/// `unplaceable`, have no `\"`, or end inside a quote.
private func escapedQuotesBeforeHeredoc(_ raw: String) -> String? {
    let bytes = Array(raw.utf8)
    let less = UInt8(ascii: "<"), newline = UInt8(ascii: "\n")
    guard let heredoc = bytes.indices.dropLast().first(where: { bytes[$0] == less && bytes[$0 + 1] == less }),
          let lineBreak = bytes[..<heredoc].lastIndex(of: newline)
    else { return nil }
    let lines = String(decoding: bytes[...lineBreak], as: UTF8.self)
    guard unplaceable.allSatisfy({ lines.contains($0) == false }),
          let respelled = escapedQuotesRespelled(Array(lines.utf8))
    else { return nil }
    return respelled + String(decoding: bytes[(lineBreak + 1)...], as: UTF8.self)
}

private enum QuoteState { case bare, single, double }

private let wordBreaks: Set<UInt8> = Set(" \t\n\r;&|()<>".utf8)

/// The text with each `'`, `"` and `\\` inside a comment written as `_`, or
/// nil when no comment holds one or a quote never closes. Outside
/// comments a backslash escapes the next byte; one before a line break
/// (it joins lines) or a quote (frozen readers open a quote there, which
/// could reach into the text as written) leaves the text as written.
private func commentsQuietened(_ bytes: [UInt8]) -> String? {
    let single = UInt8(ascii: "'"), double = UInt8(ascii: "\""), newline = UInt8(ascii: "\n")
    let backslash = UInt8(ascii: "\\")
    let unsafeAfterBackslash: Set<UInt8> = [single, double, newline, UInt8(ascii: "\r")]
    var out = bytes
    var state = QuoteState.bare
    var wordStart = true
    var inComment = false
    var changed = false
    var index = 0
    while index < bytes.count {
        let byte = bytes[index]
        defer { index += 1 }
        if inComment {
            if byte == newline {
                inComment = false
                wordStart = true
            } else if byte == single || byte == double || byte == backslash {
                out[index] = UInt8(ascii: "_")
                changed = true
            }
            continue
        }
        if byte == backslash, state != .single {
            guard index + 1 < bytes.count, unsafeAfterBackslash.contains(bytes[index + 1]) == false
            else { return nil }
            index += 1
            wordStart = false
            continue
        }
        switch state {
        case .single:
            if byte == single { state = .bare }
        case .double:
            if byte == double { state = .bare }
        case .bare:
            if byte == single {
                state = .single
            } else if byte == double {
                state = .double
            } else if byte == UInt8(ascii: "#"), wordStart {
                inComment = true
                continue
            }
            wordStart = wordBreaks.contains(byte)
            continue
        }
        wordStart = false
    }
    guard changed, state == .bare else { return nil }
    return String(decoding: out, as: UTF8.self)
}

/// The text with each `\"` inside double quotes written `"'"'"`, or nil
/// when it has none, holds a `#`, or a quote never closes.
private func escapedQuotesRespelled(_ bytes: [UInt8]) -> String? {
    let single = UInt8(ascii: "'"), double = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
    guard bytes.contains(UInt8(ascii: "#")) == false else { return nil }
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count + 8)
    var state = QuoteState.bare
    var changed = false
    var index = 0
    while index < bytes.count {
        let byte = bytes[index]
        switch state {
        case .single:
            if byte == single { state = .bare }
        case .double:
            if byte == backslash, index + 1 < bytes.count {
                if bytes[index + 1] == double {
                    out.append(contentsOf: Array("\"'\"'\"".utf8))
                    changed = true
                } else {
                    out.append(byte)
                    out.append(bytes[index + 1])
                }
                index += 2
                continue
            }
            if byte == double { state = .bare }
        case .bare:
            if byte == backslash, index + 1 < bytes.count {
                out.append(byte)
                out.append(bytes[index + 1])
                index += 2
                continue
            }
            if byte == single { state = .single } else if byte == double { state = .double }
        }
        out.append(byte)
        index += 1
    }
    guard changed, state == .bare else { return nil }
    return String(decoding: out, as: UTF8.self)
}
