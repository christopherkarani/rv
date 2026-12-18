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
        let segments: [String]
        if let split = chainHeredocTail(text) {
            segments = splitSegments(maskNonExecutingHeredocBodies(split.head)) + [split.tail]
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
                if unwrapped.workingDirectory != workingDirectory {
                    return .limited(layers: layers + peeledLayers + unwrapped.layers)
                }
                changed = true
                peeledLayers += unwrapped.layers
                rewritten.append(unwrapped.command.rawValue)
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

/// The matching view of a command, extended on chains with the matching view
/// of its unwrapped form. A later `bash -c '...'` segment has its payload
/// masked in the matching view; the unwrapped text carries the real inner
/// command, so segment parsers see both.
func chainSegmentView(of command: ShellCommand) -> String {
    let view = Normalize.matchingView(of: command.rawValue).rawValue
    let segments = splitSegments(view)
    guard segments.count > 1 || segments.first != view.trimmingCharacters(in: .whitespacesAndNewlines),
        case .complete(let unwrapped) = unwrapCommand(command),
        unwrapped.layers.isEmpty == false,
        unwrapped.command.rawValue != command.rawValue
    else {
        return view
    }
    return view + " ; " + unwrapped.command.rawValue
}

/// A chain segment after peeling its own wrappers (`sudo rm -r ~` becomes
/// `rm -r ~`), re-split because the inner text may itself chain. Segments
/// that do not peel cleanly come back unchanged.
func peeledSegments(_ segment: String) -> [String] {
    let outcome = ShellPipeline.unwrap(
        segment,
        workingDirectory: nil,
        budget: .default,
        depth: 0,
        layers: [],
        splitChains: false
    )
    guard case .complete(let unwrapped) = outcome, unwrapped.layers.isEmpty == false,
        unwrapped.workingDirectory == nil
    else {
        return [segment]
    }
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
          segments.dropLast().allSatisfy({ $0.contains("<<") == false })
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

/// An interpreter fed its program by a quoted heredoc, alone or as the
/// last segment of a chain (`cd dir && python3 - <<'EOF' … EOF`), that
/// the unwrap judges whole: it reads only (`.notWrapper`) or its effects
/// peel to shell (`tee -- file`). `head` is the chain before it without
/// its trailing separator (empty when alone); `program` is the segment
/// with its body, verbatim. Its body lines are the interpreter's, not
/// commands of their own. Nil for a shell fed a heredoc (its lines are
/// commands), a program rv cannot judge, or text after the terminator.
public func interpreterHeredocProgram(_ text: String) -> (head: String, program: String)? {
    let split: (head: String, tail: String)
    if let chained = chainHeredocTail(text) {
        split = chained
    } else if let heredoc = locateHeredoc(text), heredoc.delimiterQuoted, let range = heredoc.bodyRange,
              splitSegments(heredoc.header).count == 1 {
        let after = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard after.isEmpty == false, after.contains(where: \.isWhitespace) == false else { return nil }
        split = ("", text)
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
    return (String(head), split.tail)
}
