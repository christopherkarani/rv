import Foundation
import RVDomain

extension ShellPipeline {
    /// Unwraps every segment of a chain (`a && sudo b`, `a | xargs b`), not
    /// just the first. Returns nil when no segment is a wrapper, so the
    /// whole-text path keeps its exact pre-chain behavior. When a later
    /// segment peels, the result is the segments rejoined with `;`, each
    /// replaced by its inner command; any limited segment limits the chain.
    static func unwrapChain(
        _ text: String,
        workingDirectory: WorkingDirectory?,
        budget: UnwrapBudget,
        depth: Int,
        layers: [WrapperKind]
    ) -> UnwrapOutcome? {
        // A chain that ends in a heredoc-fed program (`cd dir; python3 -
        // <<'EOF' … EOF`): that last segment keeps its body, so the
        // program is judged as it would be alone instead of losing its
        // body to the split.
        // Commands after its terminator line (`… EOF` then `grep -n x f`)
        // are segments of their own.
        let segments: [String]
        if let split = chainHeredocSplit(text) {
            segments = (split.head.isEmpty ? [] : splitSegments(maskNonExecutingHeredocBodies(split.head)))
                + [split.tail]
                + (split.rest.isEmpty ? [] : splitSegments(maskNonExecutingHeredocBodies(split.rest)))
        } else {
            segments = splitSegments(maskNonExecutingHeredocBodies(text))
        }
        // A single segment still differs from the text when a head was
        // stripped (`time sudo rm -r ~`), so its wrappers peel too.
        guard segments.count > 1 || segments.first != text else { return nil }
        var rewritten: [String] = []
        var peeledLayers: [WrapperKind] = []
        var changed = false
        for segment in segments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == text { continue }
            let outcome = unwrap(
                trimmed,
                workingDirectory: workingDirectory,
                budget: budget,
                depth: depth,
                layers: [],
                splitChains: false
            )
            switch outcome {
            case .limited(let kinds):
                return .limited(layers: layers + peeledLayers + kinds)
            case .complete(let unwrapped):
                if unwrapped.layers.isEmpty {
                    rewritten.append(trimmed)
                    continue
                }
                changed = true
                peeledLayers += unwrapped.layers
                guard unwrapped.workingDirectory != workingDirectory else {
                    rewritten.append(unwrapped.command.rawValue)
                    continue
                }
                // A launcher's folder is its own command's, not the chain's.
                // Named as written: a `cd` before it moves a relative one.
                guard unwrapped.layers.contains(.launcher), unwrapped.command.rawValue.contains("\n") == false,
                      let folder = peeledSegmentsAndFolder(trimmed).folder
                else { return .limited(layers: layers + peeledLayers) }
                let named = renderCommand([Token(lexeme: folder, wasQuoted: folder.hasPrefix("~") == false)])
                rewritten += ["pushd " + named, unwrapped.command.rawValue, "popd"]
            }
        }
        guard changed else { return nil }
        return .complete(
            UnwrappedCommand(
                command: ShellCommand(rawValue: rewritten.joined(separator: " ; ")),
                layers: layers + peeledLayers,
                workingDirectory: workingDirectory
            )
        )
    }
}

/// What the segment parsers read of a command.
struct ChainSegmentView {
    /// The matching view, followed on a chain by the unwrapped command.
    var text: String
    /// Each reading of the whole command, for a parser that follows folders.
    var readings: [String]

    init(_ readings: [String], text: String) {
        self.readings = readings
        self.text = text
    }

    init(_ text: String) { self.init([text], text: text) }
}

/// The matching view of a command, extended on chains with its unwrapped
/// form. A later `bash -c '...'` segment has its payload masked in the
/// matching view; the unwrapped text carries the real inner command, so
/// segment parsers see both. So does one segment that starts several
/// commands (`hyperfine 'a' 'b'`). The unwrapped text is one flat list: when a
/// command moves the shell, the text as written follows, which still shows
/// what runs only after a failure, or in a shell of its own.
func chainSegmentView(of command: ShellCommand) -> ChainSegmentView {
    let view = Normalize.matchingView(of: command.rawValue).rawValue
    let segments = splitSegments(view)
    guard case .complete(let unwrapped) = unwrapCommand(command),
        unwrapped.layers.isEmpty == false,
        unwrapped.command.rawValue != command.rawValue,
        segments.count > 1 || segments.first != view.trimmingCharacters(in: .whitespacesAndNewlines)
            || splitSegments(unwrapped.command.rawValue).count > 1
    else {
        return ChainSegmentView(view)
    }
    // The unwrap keeps the body of a heredoc that ends a chain, for the
    // program it may feed. One that feeds none is no command here either
    // (`uv run make && cat > notes.md <<'EOF'`).
    let inner = maskNonExecutingHeredocBodies(unwrapped.command.rawValue)
    var readings = [view, inner]
    if splitSegments(inner).contains(where: { DirectoryTracker.moves(tokenizeFilesystemWords($0)) }) {
        readings.append(maskNonExecutingHeredocBodies(command.rawValue))
    }
    return ChainSegmentView(readings, text: view + " ; " + inner)
}

/// A chain segment after peeling its own wrappers (`sudo rm -r ~` becomes
/// `rm -r ~`), re-split because the inner text may itself chain. Segments
/// that do not peel cleanly, or that a wrapper runs in another folder, come
/// back unchanged.
func peeledSegments(_ segment: String) -> [String] {
    let peeled = peeledSegmentsAndFolder(segment)
    return peeled.folder == nil ? peeled.segments : [segment]
}

/// The same, with the folder a wrapper runs them in (`env -C`), as written.
func peeledSegmentsAndFolder(_ segment: String) -> (segments: [String], folder: String?) {
    guard let unwrapped = peeledWrappers(segment) else { return ([segment], nil) }
    return (splitSegments(unwrapped.command.rawValue), unwrapped.workingDirectory?.rawValue)
}

/// What the segment's own wrappers run; nil when it has none, or rv cannot
/// read them all.
func peeledWrappers(_ segment: String) -> UnwrappedCommand? {
    let outcome = ShellPipeline.unwrap(
        segment,
        workingDirectory: nil,
        budget: .default,
        depth: 0,
        layers: [],
        splitChains: false
    )
    guard case .complete(let unwrapped) = outcome, unwrapped.layers.isEmpty == false else { return nil }
    return unwrapped
}

/// The commands `segment` starts through wrappers of these `kinds` alone
/// (`setsid bash -c 'a; b'`), or nil when it has none, has others, or runs
/// them in another folder.
package func commandsStarted(by segment: String, through kinds: Set<WrapperKind>) -> [String]? {
    guard case .complete(let unwrapped) = unwrapCommand(ShellCommand(rawValue: segment)),
          unwrapped.layers.isEmpty == false, unwrapped.layers.allSatisfy(kinds.contains),
          unwrapped.workingDirectory == nil
    else { return nil }
    return splitSegments(unwrapped.command.rawValue)
}

/// `text` cut before its last chain segment when that segment feeds a
/// quoted heredoc and nothing follows the terminator line (`cd dir;
/// python3 - <<'EOF' … EOF`): the head, and the segment with its body,
/// both verbatim. Nil when the body cannot be placed, the delimiter is
/// unquoted (the shell expands the body), the segment the split yields
/// is not the header's literal tail, an earlier segment holds a heredoc
/// too, or the segment is a pipe's right side.
func chainHeredocTail(_ text: String) -> (head: String, tail: String)? {
    guard let heredoc = locateHeredoc(text), heredoc.delimiterQuoted,
          let range = heredoc.bodyRange
    else { return nil }
    let after = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    guard after.isEmpty == false, after.contains(where: \.isWhitespace) == false else { return nil }
    let header = String(heredoc.header.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
    let segments = splitSegments(header)
    guard segments.count > 1,
          let last = segments.last?.trimmingCharacters(in: .whitespacesAndNewlines),
          last.contains("<<"), header.hasSuffix(last),
          segments.dropLast().allSatisfy({ mayHoldHeredoc($0) == false })
    else { return nil }
    let cut = header.count - last.count
    let head = String(text.prefix(cut))
    let headEnd = head.reversed().drop(while: { $0 == " " || $0 == "\t" })
    guard let separator = headEnd.first, separator == ";" || separator == "\n"
            || (separator == "&" && headEnd.dropFirst().first == "&")
            || (separator == "|" && headEnd.dropFirst().first == "|")
    else { return nil }
    return (head, String(text.dropFirst(cut)))
}

/// `chainHeredocTail`, or a quoted heredoc segment with commands after
/// its terminator line (`cd dir && python3 - <<'EOF' … EOF` then `grep -n
/// x f`): the chain before it (empty when it starts the text), the
/// segment with its body up to its terminator line, and the text after
/// that line, all verbatim. `rest` is empty only in the
/// `chainHeredocTail` case. Nil under `chainHeredocTail`'s conditions on
/// the head, or when the terminator line cannot be found.
func chainHeredocSplit(_ text: String) -> (head: String, tail: String, rest: String)? {
    if let split = chainHeredocTail(text) { return (split.head, split.tail, "") }
    guard let heredoc = locateHeredoc(text), heredoc.delimiterQuoted, let range = heredoc.bodyRange,
          text.hasPrefix(heredoc.header + "\n")
    else { return nil }
    let header = String(heredoc.header.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
    let segments = splitSegments(header)
    // The operator is read off the last segment alone: an earlier one
    // holds no `<<` outside single quotes (`sed 's|[1<<20]|…|'`).
    guard let last = segments.last?.trimmingCharacters(in: .whitespacesAndNewlines),
          last.contains("<<"), header.hasSuffix(last),
          segments.dropLast().allSatisfy({ mayHoldHeredoc($0) == false }),
          let operatorRange = HeredocAside.lastOperator(in: last),
          let terminatorEnd = HeredocAside.terminatorEnd(
              text, after: range.upperBound, operator: String(last[operatorRange])),
          terminatorEnd < text.endIndex
    else { return nil }
    let rest = String(text[terminatorEnd...])
    guard rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return nil }
    let cut = header.count - last.count
    let head = String(text.prefix(cut))
    if head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
        let headEnd = head.reversed().drop(while: { $0 == " " || $0 == "\t" })
        guard let separator = headEnd.first, separator == ";" || separator == "\n"
                || (separator == "&" && headEnd.dropFirst().first == "&")
                || (separator == "|" && headEnd.dropFirst().first == "|")
        else { return nil }
    }
    let tailEnd = text.index(before: terminatorEnd)
    let start = text.index(text.startIndex, offsetBy: cut)
    return (head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : head,
            String(text[start..<tailEnd]), rest)
}

/// Whether `segment` may open a heredoc: a `<<` anywhere but inside single
/// quotes (`sed 's|[1<<20]|…|'` opens none). Any `<<` in a segment with a
/// substitution counts: fails closed.
private func mayHoldHeredoc(_ segment: String) -> Bool {
    guard segment.contains("<<") else { return false }
    // Quotes nest inside a substitution (`"$(echo "it's")"`): not followed here.
    if segment.contains("$(") || segment.contains("`") { return true }
    enum Quote { case bare, single, ansi, double }
    var quote = Quote.bare
    var chars = segment.makeIterator()
    var previous: Character?
    while let char = chars.next() {
        let before = previous
        previous = char
        switch quote {
        case .single:
            if char == "'" { quote = .bare }
        case .ansi:
            if char == "\\" { _ = chars.next(); previous = nil } else if char == "'" { quote = .bare }
        case .bare, .double:
            if char == "\\" { _ = chars.next(); previous = nil; continue }
            if char == "\"" { quote = quote == .double ? .bare : .double; continue }
            if char == "'", quote == .bare { quote = before == "$" ? .ansi : .single; continue }
            if char == "<", before == "<" { return true }
        }
    }
    return false
}

/// An interpreter fed its program by a quoted heredoc, alone or as the
/// last segment of a chain (`cd dir && python3 - <<'EOF' … EOF`), that
/// the unwrap judges whole: it reads only (`.notWrapper`) or its effects
/// peel to shell (`tee -- file`). `head` is the chain before it without
/// its trailing separator (empty when alone); `program` is the segment
/// with its body, verbatim. Its body lines are the interpreter's, not
/// commands of their own. Nil for a shell fed a heredoc (its lines are
/// commands), a program rv cannot judge, or text after the terminator
/// (`interpreterHeredocChain` takes that).
public func interpreterHeredocProgram(_ text: String) -> (head: String, program: String)? {
    guard let chain = interpreterHeredocChain(text), chain.rest.isEmpty else { return nil }
    return (chain.head, chain.program)
}

/// `interpreterHeredocProgram`, also with commands after the terminator
/// line (`python3 - <<'EOF' … EOF` then `grep -n x f`): `rest` is that
/// text, verbatim, read as commands of its own (empty when none).
public func interpreterHeredocChain(_ text: String) -> (head: String, program: String, rest: String)? {
    let split: (head: String, tail: String, rest: String)
    if let chained = chainHeredocSplit(text) {
        split = chained
    } else if let heredoc = locateHeredoc(text), heredoc.delimiterQuoted, let range = heredoc.bodyRange,
              splitSegments(heredoc.header).count == 1 {
        let after = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard after.isEmpty == false, after.contains(where: \.isWhitespace) == false else { return nil }
        split = ("", text, "")
    } else {
        return nil
    }
    switch peelExecutingSink(split.tail, workingDirectory: nil) {
    case .notWrapper?:
        break
    case .next(_, let kind, _)? where kind == .python || kind == .node || kind == .ruby:
        break
    default:
        return nil
    }
    var head = Substring(split.head)
    while let last = head.last, last == " " || last == "\t" || last == "\n" || last == ";" || last == "&" || last == "|" {
        head.removeLast()
    }
    return (String(head), split.tail, split.rest)
}
