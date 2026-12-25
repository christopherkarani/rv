import RVDomain
import Foundation

enum SecretPathGuard {
    /// Path candidates one segment scans in full. A perf bound, not a
    /// policy: an agent that reads, greps or copies a long file list (60,
    /// 200 notes) is scanned operand by operand; only past this many does
    /// the scan stop and the command fail closed (`operand-overflow`).
    static let candidateCap = 1_024

    /// Synthetic ruleID for commands whose operand count makes them
    /// unverifiable: more path candidates exist than `candidateCap` scans.
    /// Fail closed instead of silently skipping the excess operands.
    static let overflowPatternName = "operand-overflow"
    static let overflowDenialReason = "Too many path operands to analyze; refusing without a secret-path scan."

    /// Synthetic ruleID for commands whose operands cannot be modelled
    /// exactly (`find -regex … -exec`, a `man` pager command): over-deny.
    static let unmodelledPatternName = "unmodelled-operand"
    static let unmodelledDenialReason = "Command operands cannot be analyzed for secret paths; refusing."

    /// A bare command name (`less`, `cat`): run as a pager it reads nothing a
    /// secret path names.
    static func isPlainCommandName(_ value: String) -> Bool {
        value.isEmpty == false
            && value.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "+" }
    }

    static func firstHit(
        in matchingView: MatchingView,
        catalog: SecretPathCatalog,
        includeMetadata: Bool = false,
        resolution: SecretPathResolution? = nil,
        exempts: SecretPathExemption? = nil
    ) -> RuleMatch? {
        var memo = EvaluationMemo()
        return firstHit(
            in: matchingView, catalog: catalog, includeMetadata: includeMetadata,
            resolution: resolution, exempts: exempts, memo: &memo)
    }

    /// `firstHit`, with each haystack's candidate spellings derived once per
    /// call (`memo`); resolution and exemption run on every ask.
    static func firstHit(
        in matchingView: MatchingView,
        catalog: SecretPathCatalog,
        includeMetadata: Bool = false,
        resolution: SecretPathResolution? = nil,
        exempts: SecretPathExemption? = nil,
        topLevel: [String]? = nil,
        memo: inout EvaluationMemo
    ) -> RuleMatch? {
        guard !catalog.rules.isEmpty else { return nil }
        let view = matchingView.rawValue
        if let hit = firstHit(
            inView: view, catalog: catalog, includeMetadata: includeMetadata, resolution: resolution,
            exempts: exempts, topLevel: topLevel, memo: &memo)
        {
            return hit
        }
        // A quote the view kept alone (`cat $(echo ')'; find ~/.config/rv)`
        // reads `cat $(echo '); find …)`) swallows the words after it: read
        // the view again with its quotes as blanks.
        let singles = view.filter { $0 == "'" }.count
        let doubles = view.filter { $0 == "\"" }.count
        guard singles % 2 == 1 || doubles % 2 == 1 else { return nil }
        let dequoted = String(view.map { $0 == "'" || $0 == "\"" ? " " : $0 })
        return firstHit(
            inView: dequoted, catalog: catalog, includeMetadata: includeMetadata, resolution: resolution,
            exempts: exempts, memo: &memo)
    }

    private static func firstHit(
        inView matchingView: String,
        catalog: SecretPathCatalog,
        includeMetadata: Bool,
        resolution: SecretPathResolution?,
        exempts: SecretPathExemption?,
        topLevel: [String]? = nil,
        memo: inout EvaluationMemo
    ) -> RuleMatch? {
        var view = matchingView
        if includeMetadata == false {
            let atTop = TopLevelSegments(view: matchingView, pieces: topLevel ?? [])
            view = blankingUnconsumedListings(memo.segments(of: view), in: view, atTop: atTop)
            view = blankingReadableRVLogs(memo.segments(of: view), in: view, atTop: atTop)
        }
        let segments = memo.segments(of: view)
        func scan(_ haystack: String, treatOverflowAsDenial: Bool, memo: inout EvaluationMemo) -> RuleMatch? {
            firstHit(
                inHaystack: haystack,
                scan: spellingScan(of: haystack, catalog: catalog, includeMetadata: includeMetadata, memo: &memo),
                searchText: view,
                treatOverflowAsDenial: treatOverflowAsDenial,
                resolution: resolution,
                exempts: exempts
            )
        }
        /// A segment, and one that ends in a group (`bash -c (cat .env)`, its
        /// quotes gone in the view) without the parens that close it: they
        /// are no part of its last word.
        func scanSegment(_ segment: String, memo: inout EvaluationMemo) -> RuleMatch? {
            if let hit = scan(segment, treatOverflowAsDenial: true, memo: &memo) { return hit }
            guard segment.hasSuffix(")"), segment.contains(" (") else { return nil }
            let open = String(segment.reversed().drop { $0 == ")" || $0 == " " }.reversed())
            return scan(open, treatOverflowAsDenial: true, memo: &memo)
        }
        if segments.count > 1 {
            for segment in segments {
                if let hit = scanSegment(segment, memo: &memo) { return hit }
            }
            // Whole-view fallback: every segment scan already ran to
            // completion (an overflow denies above), so an operand drop from
            // the joined scan is an aggregate of fully scanned segments, not
            // a scan defect. Only a rule hit is significant here. A segment
            // that only lists names (`ls ~/.config/rv`, `du -sh x`) was read
            // whole above: its words are blanked, so the head of an earlier
            // segment (`pgrep x; ls ~/.config/rv`) never claims them.
            let joined = blankingSearchSegments(
                segments, in: blankingMetadataSegments(segments, in: view, includeMetadata: includeMetadata))
            return scan(joined, treatOverflowAsDenial: false, memo: &memo)
        }
        if let hit = scan(view, treatOverflowAsDenial: true, memo: &memo) { return hit }
        // `(cat .env)`: the view's last word is `.env)`, the segment's is not.
        return segments.first.flatMap { scanSegment($0, memo: &memo) }
    }

    /// `view` with each segment that a metadata head (`ls`, `stat`, `du`,
    /// `test`) runs blanked to spaces, when metadata reads are not
    /// guarded. A segment not found in `view` as written, or piped on to
    /// another command, stays.
    private static func blankingMetadataSegments(
        _ segments: [String], in view: String, includeMetadata: Bool
    ) -> String {
        guard includeMetadata == false else { return view }
        var blanked = view
        for segment in segments {
            let words = droppingListingWrapper(ShellPipeline.tokenize(segment))
            guard let head = words.first, head.wasQuoted == false,
                  let range = boundedRange(of: segment, in: blanked),
                  // Its names piped on (`ls ~/.config/rv/* | xargs cat`) may be
                  // opened, unless a text filter only prints them (`| head`).
                  pipesOnlyToTextFilter(blanked[range.upperBound...])
            else { continue }
            guard headKind(basename(head.lexeme)) == .metadata else { continue }
            blanked.replaceSubrange(range, with: String(repeating: " ", count: blanked[range].count))
        }
        return blanked
    }

    /// What follows a segment: no pipe, or a pipeline of filters that
    /// each print their input as text and open no name they read (`| head
    /// -1 | wc -l`). `| head | xargs cat` opens what the listing named, and
    /// so does `| head |` with `xargs cat` on the next line. `|&`, a pipe
    /// with nothing after it, and the end of a group or a loop (`{ du x; }
    /// | xargs cat`), whose output may be read on, are no such pipeline.
    static func pipesOnlyToTextFilter(_ rest: Substring) -> Bool {
        let (pipeline, after) = pipeline(rest)
        guard closesGroup(after) == false else { return false }
        guard let pipe = pipeline.firstIndex(of: "|") else { return true }
        let trimmed = pipeline[pipe...]
        return trimmed.dropFirst().split(separator: "|", omittingEmptySubsequences: false).allSatisfy { stage in
            let head = stage.split(whereSeparator: { " \t\n)".contains($0) }).first.map(String.init) ?? ""
            return textFilters.contains(head)
        }
    }

    /// `text` up to the end of the pipeline it starts in, and the rest. A
    /// pipeline goes on past a line break right after its `|` and past a
    /// backslash and a line break; it ends at `;`, `&`, `||` or any other
    /// line break. The `&` of a redirect (`2>&1`, `&>f`) and of `|&` ends
    /// nothing.
    static func pipeline(_ text: Substring) -> (pipeline: String, rest: Substring) {
        var taken = ""
        var index = text.startIndex
        var awaitsStage = false
        // The segment list cuts `2>&1` at its `&`: `text` may start there.
        var last: Character? = index > text.base.startIndex ? text.base[text.base.index(before: index)] : nil
        while index < text.endIndex {
            let char = text[index]
            let next = text.index(after: index)
            let following = next < text.endIndex ? text[next] : nil
            if char == "\\", following == "\n" {
                taken.append(" ")
                index = text.index(after: next)
                continue
            }
            if char == ";" || (char == "\n" && awaitsStage == false) || (char == "|" && following == "|") { break }
            if char == "&", last != ">", last != "<", last != "|", following != ">" { break }
            if char == "|" { awaitsStage = true } else if char.isWhitespace == false { awaitsStage = false }
            taken.append(char)
            last = char
            index = next
        }
        return (taken, text[index...])
    }

    /// Whether a group (a function's body too) that began earlier closes in
    /// `text`, or a loop or `if` does with its output read on: `done`, `fi`
    /// or `esac` before a `|` or `>`.
    private static func closesGroup(_ text: Substring) -> Bool {
        EngineRegex.groupCloseReadOn.isMatched(in: String(text), whenBroken: true)
    }

    /// The first place `segment` stands in `text` as a whole segment: with
    /// a blank or a list or pipe character (or nothing) on either side, so
    /// `du x` is never found inside `du x/*`.
    static func boundedRange(of segment: String, in text: String) -> Range<String.Index>? {
        boundedRanges(of: segment, in: text, upTo: 1).first
    }

    /// The characters that end a segment in a view.
    static let segmentEdges: Set<Character> = [" ", "\t", "\n", ";", "&", "|", "(", ")"]

    /// How many times `segment` stands in `text` between segment edges
    /// (overlapping copies counted too).
    static func boundedOccurrences(of segment: String, in text: String) -> Int {
        boundedRanges(of: segment, in: text, upTo: 2).count
    }

    private static func boundedRanges(of segment: String, in text: String, upTo limit: Int) -> [Range<String.Index>] {
        guard segment.isEmpty == false else { return [] }
        var ranges: [Range<String.Index>] = []
        var from = text.startIndex
        while from < text.endIndex, let found = text.range(of: segment, range: from..<text.endIndex) {
            let before = found.lowerBound == text.startIndex
                || segmentEdges.contains(text[text.index(before: found.lowerBound)])
            let after = found.upperBound == text.endIndex || segmentEdges.contains(text[found.upperBound])
            if before, after {
                ranges.append(found)
                if ranges.count == limit { break }
            }
            from = text.index(after: found.lowerBound)
        }
        return ranges
    }

    private static let textFilters: Set<String> = ["head", "tail", "wc", "sort", "uniq", "cut", "column", "tr"]

    /// The haystack's candidate operands, each expanded to the spellings it
    /// can open, flattened in scan order. Pure in (haystack, metadata, catalog).
    private static func spellingScan(
        of haystack: String, catalog: SecretPathCatalog, includeMetadata: Bool, memo: inout EvaluationMemo
    ) -> SecretSpellingScan {
        let key = SpellingKey(haystack: haystack, includeMetadata: includeMetadata)
        if memo.isEnabled, let known = memo.secretSpellings[key], known.catalog == catalog { return known }
        let scan = candidates(in: haystack, includeMetadata: includeMetadata)
        var flattened = SecretSpellingScan(
            catalog: catalog, unmodelled: scan.unmodelled, overflowed: scan.overflowed, spellings: [])
        if scan.unmodelled == false {
            for (index, operand) in scan.candidates.enumerated() {
                let expands = index < scan.expands.count ? scan.expands[index] : true
                let matching = index < scan.matching.count ? scan.matching[index] : .shell
                flattened.spellings += spellings(of: operand, catalog: catalog, expands: expands, matching: matching)
            }
        }
        if memo.isEnabled { memo.secretSpellings[key] = flattened }
        return flattened
    }

    private static func firstHit(
        inHaystack haystack: String,
        scan: SecretSpellingScan,
        searchText: String,
        treatOverflowAsDenial: Bool,
        resolution: SecretPathResolution? = nil,
        exempts: SecretPathExemption? = nil
    ) -> RuleMatch? {
        if scan.unmodelled {
            return overflowHit(
                searchText: searchText, pattern: unmodelledPatternName, reason: unmodelledDenialReason)
        }
        if treatOverflowAsDenial, scan.overflowed {
            return overflowHit(searchText: searchText)
        }
        for candidate in scan.spellings {
            // The resolved spelling is authoritative: a symlinked operand
            // IS its target, so the typed spelling participates only when
            // no distinct target exists. An exemption on one spelling never
            // vouches for the other, so scanning continues until a
            // non-exempt hit breaks out.
            let spelling = resolved(candidate, resolution: resolution) ?? candidate
            if let rule = scan.catalog.firstMatch(of: spelling),
               !isExempt(spelling, rule, exempts: exempts) {
                return hit(spelling, rule: rule, searchText: searchText)
            }
        }
        return nil
    }

    /// The spellings one operand word can open, typed spelling first: the
    /// shell drops backslash escapes (`\.env`), an input redirect or curl's
    /// `@` names a file (`<.env`, `-d@.env`), and a glob or brace word
    /// (`.env*`, `{.env,x}`, `~/.ss*/id_*`) opens whatever it matches, so a
    /// catalog name it can select stands in for it. `expands` is false for an
    /// option value (`--exclude='.*'`), which the shell never globs.
    static func spellings(
        of operand: String,
        catalog: SecretPathCatalog,
        expands: Bool = true,
        matching: SecretPathGlob.Matching = .shell
    ) -> [String] {
        var out = [operand]
        func add(_ spelling: String) {
            if spelling.isEmpty == false, out.contains(spelling) == false { out.append(spelling) }
        }
        var plain = unescapeBackslashPairs(operand)
        if let index = plain.firstIndex(where: { $0.isNumber == false }), plain[index] == "<",
            plain[plain.index(after: index)...].first.map({ $0 != "<" && $0 != "(" }) ?? false
        {
            plain = String(plain[plain.index(after: index)...])
            // `<>FILE` opens FILE read-write.
            if plain.hasPrefix(">") { plain.removeFirst() }
        }
        while plain.hasPrefix("@") { plain.removeFirst() }
        add(plain)
        // `curl -F f=@.env`, `f=<.env`, httpie `f@.env`: the file follows an
        // `@` or `=<` inside the word, and runs to a `;` (curl's field
        // options) or a `,` (curl's file list).
        var wordForms = [plain]
        for marker in ["@", "=<"] {
            guard let range = plain.range(of: marker) else { continue }
            var tail = String(plain[range.upperBound...])
            while tail.hasPrefix("@") || tail.hasPrefix("<") { tail.removeFirst() }
            wordForms.append(tail)
        }
        for form in wordForms {
            wordForms.append(contentsOf: form.split(whereSeparator: { ";,".contains($0) }).map(String.init))
        }
        for form in wordForms.dropFirst() { add(form) }
        if matching != .shell {
            // A find pattern is matched against names, never brace-expanded.
            for selected in SecretPathGlob.selections(plain, catalog: catalog, matching: matching) { add(selected) }
            if matching == .findNameFolded { add(plain.lowercased()) }
        } else if expands {
            for form in wordForms where form.contains(where: { "*?[{".contains($0) }) {
                for selected in SecretPathGlob.selections(form, catalog: catalog) { add(selected) }
            }
        }
        return out
    }

    /// Deny-by-default match for unverifiable input. `matchedText` stays nil
    /// so exemption lookup can never suppress it.
    private static func overflowHit(
        searchText: String,
        pattern: String = overflowPatternName,
        reason: String = overflowDenialReason
    ) -> RuleMatch {
        let ruleID = RuleID(pack: .coreSecrets, pattern: pattern)
        return RuleMatch(
            ruleID: ruleID,
            severity: .high,
            reason: reason,
            regex: nil,
            matchedText: nil,
            searchText: searchText
        )
    }

    private static func resolved(
        _ candidate: String,
        resolution: SecretPathResolution?
    ) -> String? {
        guard let resolution else { return nil }
        guard let target = resolution.resolve(candidate), !target.isEmpty else {
            return nil
        }
        // Identity expansion carries no new information.
        return target == candidate ? nil : target
    }

    private static func isExempt(
        _ path: String,
        _ rule: SecretPathRule,
        exempts: SecretPathExemption?
    ) -> Bool {
        exempts?(path, rule) ?? false
    }

    private static func hit(
        _ path: String,
        rule: SecretPathRule,
        searchText: String
    ) -> RuleMatch {
        RuleMatch(
            ruleID: RuleID(pack: .coreSecrets, pattern: rule.pattern),
            severity: .high,
            reason: rule.reason,
            regex: nil,
            matchedText: path,
            searchText: searchText
        )
    }

    private static func candidates(in haystack: String, includeMetadata: Bool) -> OperandScan {
        // C1: lex via the shared pipeline, then route on the head word. The
        // args array is built manually (not via Argv(tokens:)) so newline
        // lexemes survive: they are load-bearing operands below, exactly as
        // when the old `tokenizeCommand` stream carried them. A leading "\n"
        // routes to `.other` (basename can never equal a head name), and
        // interior "\n" words count as grep positionals and find path operands.
        // Routing happens first so `.nonPath` and metadata-excluded inputs
        // return before the args array is materialized.
        let tokens = ShellPipeline.tokenize(haystack)
        guard tokens.isEmpty == false else { return .empty }
        return argvCandidates(tokens.flatMap(splitGluedRedirects), includeMetadata: includeMetadata)
    }

    /// `cat<.env`, `cat .env>out`: an unquoted redirect glued to the word
    /// before it ends that word, and an input one still opens its file. Split
    /// off, it reads like the spaced `cat <.env`; splitting a literal `\<`
    /// over-claims a read, which only fails closed.
    private static func splitGluedRedirects(_ token: ShellPipeline.Token) -> [String] {
        guard token.wasQuoted == false || token.isRedirectStructural,
            token.lexeme.contains(where: { $0 == "<" || $0 == ">" })
        else {
            return [token.lexeme]
        }
        return RedirectOperatorLexer.splitWords(token.lexeme)
    }

    /// Candidates of one argv, routed on its head word. `find -exec` routes
    /// its inner command through here too.
    fileprivate static func argvCandidates(_ argv: [String], includeMetadata: Bool) -> OperandScan {
        guard let head = argv.first else { return .empty }
        // `$(<.env)` and `<.env cat`: an input redirect in head position reads
        // its file whatever command follows.
        if head.hasPrefix("<") {
            return otherCandidates(argv)
        }
        // `timeout 30 find ~/.config/rv -name x` lists like the find it runs.
        if let inner = listingWrapperInner(argv) {
            return argvCandidates(inner, includeMetadata: includeMetadata)
        }
        let name = basename(head)
        let kind = headKind(name)
        // Deferred so only the consuming arm pays for materialization.
        func args() -> [String] { Array(argv.dropFirst()) }
        switch kind {
        case .nonPath:
            return .empty
        case .grep:
            return grepCandidates(args(), head: name.lowercased())
        case .find:
            return findCandidates(args(), includeMetadata: includeMetadata)
        case .metadata:
            guard includeMetadata else { return .empty }
            return otherCandidates(args())
        case .man:
            return manCandidates(args())
        case .other:
            return otherCandidates(droppingLeftOut(args(), of: name.lowercased()))
        }
    }

    /// Full per-segment scan: the candidates retained up to `candidateCap`
    /// (perf bound) plus whether any candidate operand was dropped because
    /// of that bound. Dropped operands are exactly what a padded
    /// `cat 1 … 64 ~/.ssh/id_rsa` relies on, so callers must treat overflow
    /// as denial, not as a skip.
    fileprivate struct OperandScan: Sendable {
        var candidates: [String]
        var overflowed: Bool
        /// Per candidate: whether the shell expands it as a word, so a glob
        /// in it opens what it matches. Option values are never expanded.
        var expands: [Bool] = []
        /// Per candidate: how a glob in it selects names. Shell by default;
        /// a `find` name or path pattern has no dotfile rule.
        var matching: [SecretPathGlob.Matching] = []
        /// Set when the operands cannot be modelled exactly (a regex predicate
        /// next to `-exec`, a `man` pager command): the scan denies.
        var unmodelled = false

        static let empty = OperandScan(candidates: [], overflowed: false)

        /// Adds one candidate, or records the overflow the caller fails closed on.
        mutating func add(_ value: String, expands: Bool, matching: SecretPathGlob.Matching = .shell) {
            guard value.isEmpty == false else { return }
            guard candidates.count < SecretPathGuard.candidateCap else {
                overflowed = true
                return
            }
            candidates.append(value)
            self.expands.append(expands)
            self.matching.append(matching)
        }
    }
}

private enum HeadKind {
    case nonPath
    case grep
    case find
    case metadata
    case man
    case other
}

private func headKind(_ argv0: String) -> HeadKind {
    switch argv0.lowercased() {
    case "echo", "printf":
        return .nonPath
    // Search tools and pattern-first data readers: the first positional is
    // the pattern or program, the rest are files.
    case "grep", "rg", "egrep", "fgrep", "ripgrep", "ag", "ack", "jq", "awk", "gawk", "mawk", "nawk":
        return .grep
    case "find":
        return .find
    case "ls", "test", "stat":
        return .metadata
    case "man":
        return .man
    default:
        return .other
    }
}

private enum OperandFlag {
    case regexp(attached: String?)
    case file(attached: String?)
    /// A file-selecting glob (`rg -g .env`, `grep --include .env`): its value
    /// names files the search reads, and the pattern is still positional.
    case glob(attached: String?, fold: Bool = false)
    case files
    /// `-m=1`; the first letter of `-e=x` or `-f=x` still gives the pattern.
    case equalsValue(String, givesPattern: Bool = false)
    /// An option whose value is the next word or words.
    case takes(OptionArity)
    case ignore
}

/// Maps one grammar token to the guard's grep operand role.
///
/// Total over `FlagToken`: `.positional` yields `nil`, matching the legacy
/// `parseFlag` returning `nil` for non-dash words. `.terminator` also yields
/// `nil` (legacy `parseFlag("--")` was `nil`), but the caller consumes it
/// first, exactly as the legacy loop tested `decoded == "--"` before calling
/// `parseFlag`. `classify` never emits `.dangling`, so that arm only exists
/// for totality.
private func operandFlag(for token: FlagToken, spec: GrepArgvSpec) -> OperandFlag? {
    switch token {
    case .positional, .terminator, .dangling, .loneDash:
        return nil
    case .long(let name, let attached):
        // GNU getopt also takes a long name cut short: `--reg=KEY`.
        switch ["regexp", "include"].first(where: { name.count > 2 && $0.hasPrefix(name) }) ?? name {
        case "regexp":
            return .regexp(attached: attached)
        case "file":
            return .file(attached: attached)
        case "files":
            // Attached values are ignored here, as before: `--files=x` was
            // `.files`, never `.equalsValue`.
            return .files
        case "glob", "include":
            return .glob(attached: attached)
        case "iglob":
            return .glob(attached: attached, fold: true)
        default:
            if let attached {
                if SecretPathGuard.searchOptionsLeavingOut.contains(name) { return .ignore }
                return .equalsValue(attached)
            }
            return .ignore
        }
    case .shorts(let letters, _):
        return shortFlag(letters, spec: spec)
    case .shortEquals(let name, let value):
        switch shortFlag(Array(name + "=" + value), spec: spec) {
        case .regexp, .file: return .equalsValue(value, givesPattern: true)
        default: return .equalsValue(value)
        }
    }
}

/// Reads a cluster as getopt does: the first letter that takes a value takes
/// the rest of the word (`-eKEY`, `-rf.env`, `-C1`), or else the next word.
private func shortFlag(_ letters: [Character], spec: GrepArgvSpec) -> OperandFlag {
    for (index, letter) in letters.enumerated() {
        let rest = String(letters[(index + 1)...])
        let attached = rest.isEmpty ? nil : rest
        if let arity = spec.options["-" + String(letter)] {
            return attached == nil ? .takes(arity) : .ignore
        }
        switch letter {
        // jq's own `-e` takes nothing: the next word stays the filter.
        case "e" where spec.bareE == false: return .regexp(attached: attached)
        case "e" where letters.contains("f") == false: return .regexp(attached: nil)
        case "f": return .file(attached: attached)
        case "g": return .glob(attached: attached)
        default: continue
        }
    }
    return .ignore
}

private func operandCandidate(_ decoded: String) -> String? {
    if decoded == "--" { return nil }
    if decoded.hasPrefix("-") {
        guard let eq = decoded.firstIndex(of: "="), eq > decoded.startIndex else {
            // `-T.env`, `-d@.env`: a short option's attached value. A plain
            // flag cluster (`-la`) yields letters no catalog rule names.
            let letter = decoded.dropFirst().first
            guard decoded.hasPrefix("--") == false, decoded.count > 2,
                let letter, letter.isASCII, letter.isLetter
            else { return nil }
            return String(decoded.dropFirst(2))
        }
        return String(decoded[decoded.index(after: eq)...])
    }
    if let eq = decoded.firstIndex(of: "="), eq > decoded.startIndex {
        return String(decoded[decoded.index(after: eq)...])
    }
    return decoded
}

/// How many words an option takes as its value. The value is neither the
/// pattern nor a file (`grep -C 2 "id_rsa" docs` searches `docs` for
/// `id_rsa`), except `fileSecond`, whose second word names a file it reads
/// (`jq --rawfile v .env`).
private enum OptionArity: Equatable {
    case one
    case two
    case fileSecond
}

/// One grep-family head's argument grammar, as data: the options that take
/// separate value words. The pattern/file roles of `-e`, `-f`, `-g` and
/// their long forms are shared by every head (`operandFlag`).
private struct GrepArgvSpec {
    var options: [String: OptionArity] = [:]
    /// `-e` is a switch, not a pattern (jq).
    var bareE = false

    init(one: [String] = [], two: [String] = [], fileSecond: [String] = []) {
        for option in one { options[option] = .one }
        for option in two { options[option] = .two }
        for option in fileSecond { options[option] = .fileSecond }
    }

    static func of(_ head: String) -> GrepArgvSpec {
        switch head {
        case "grep", "egrep", "fgrep":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "-d", "-D", "--context", "--after-context", "--before-context",
                "--max-count", "--exclude", "--exclude-dir", "--exclude-from", "--binary-files", "--label",
                "--devices", "--directories", "--group-separator",
            ])
        case "rg", "ripgrep":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "-t", "-T", "-M", "-j", "-E", "-d", "--type", "--type-not", "--type-add",
                "--type-clear", "--context", "--after-context", "--before-context", "--max-count", "--max-columns",
                "--max-depth", "--max-filesize", "--threads", "--sort", "--sortr", "--encoding", "--pre", "--pre-glob",
                "--colors", "--color", "--engine", "--replace", "--context-separator", "--field-match-separator",
                "--path-separator", "--ignore-file", "--dfa-size-limit", "--regex-size-limit",
            ])
        case "ag":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "-G", "-g", "--after", "--before", "--context", "--max-count", "--depth",
                "--ignore", "--ignore-dir", "--file-search-regex", "--pager", "--path-to-ignore",
            ])
        case "ack":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "--after-context", "--before-context", "--context", "--max-count", "--type",
                "--ignore-dir", "--ignore-file", "--output", "--pager",
            ])
        case "jq":
            var spec = GrepArgvSpec(
                one: ["--indent"], two: ["--arg", "--argjson"], fileSecond: ["--slurpfile", "--rawfile"])
            spec.bareE = true
            return spec
        case "awk", "gawk", "mawk", "nawk":
            return GrepArgvSpec(one: ["-v", "-F", "--assign", "--field-separator"])
        default:
            return GrepArgvSpec()
        }
    }
}

/// What the previous word says the next one is. One case at a time: the
/// old walker's separate flags (`expectRegexp`, `expectFile`, `expectGlob`,
/// `skipValues`, `fileAfterSkip`) could not all be meaningful together.
private enum GrepPending: Equatable {
    case none
    case pattern
    case file
    case glob(fold: Bool)
    /// `count` value words still to skip; then a file word when `thenFile`.
    case skip(count: Int, thenFile: Bool)
}

/// The walk's whole state, threaded through `step` as one value.
private struct GrepArgvScan {
    var pending = GrepPending.none
    /// The first positional is still the pattern: no `-e`/`-f`/`--files`
    /// gave one and no positional took the role yet.
    var patternIsPositional = true
    var afterDoubleDash = false

    /// Reads one word. A pending value consumes it verbatim (even `--` or a
    /// dash-led word); after `--` every word is positional.
    mutating func step(_ word: String, spec: GrepArgvSpec, into scan: inout SecretPathGuard.OperandScan) {
        switch pending {
        case .skip(let count, let thenFile):
            pending = count > 1 ? .skip(count: count - 1, thenFile: thenFile) : (thenFile ? .file : .none)
            return
        case .pattern:
            pending = .none
            return
        case .file:
            pending = .none
            scan.add(word, expands: true)
            return
        case .glob(let fold):
            pending = .none
            addGlob(word, fold: fold, into: &scan)
            return
        case .none:
            break
        }
        if afterDoubleDash {
            positional(word, into: &scan)
            return
        }
        if let arity = spec.options[word] {
            skipValue(arity)
            return
        }
        // Classified lazily so the token work stops at the loop boundary
        // once every remaining word is a non-candidate.
        let token = FlagToken.classify(word)
        if case .terminator = token {
            afterDoubleDash = true
            return
        }
        guard let flag = operandFlag(for: token, spec: spec) else {
            positional(word, into: &scan)
            return
        }
        switch flag {
        case .regexp(let attached):
            patternIsPositional = false
            if attached == nil { pending = .pattern }
        case .file(let attached):
            patternIsPositional = false
            if let attached { scan.add(attached, expands: true) } else { pending = .file }
        case .files:
            patternIsPositional = false
        case .glob(let attached, let fold):
            if let attached { addGlob(attached, fold: fold, into: &scan) } else { pending = .glob(fold: fold) }
        case .equalsValue(let value, let givesPattern):
            if givesPattern { patternIsPositional = false }
            scan.add(value, expands: false)
        case .takes(let arity):
            skipValue(arity)
        case .ignore:
            break
        }
    }

    private mutating func skipValue(_ arity: OptionArity) {
        switch arity {
        case .one: pending = .skip(count: 1, thenFile: false)
        case .two: pending = .skip(count: 2, thenFile: false)
        case .fileSecond: pending = .skip(count: 1, thenFile: true)
        }
    }

    private mutating func positional(_ word: String, into scan: inout SecretPathGuard.OperandScan) {
        if patternIsPositional {
            patternIsPositional = false
        } else {
            scan.add(word, expands: true)
        }
    }

    /// `!` negates a glob: an exclusion names files the search skips. A
    /// search glob matches names with no dotfile rule (`-g '*env'` reads
    /// `.env`).
    private func addGlob(_ glob: String, fold: Bool, into scan: inout SecretPathGuard.OperandScan) {
        guard glob.hasPrefix("!") == false else { return }
        scan.add(glob, expands: true, matching: fold ? .findNameFolded : .findName)
    }
}

/// Grep-family candidate extraction: one fold of `GrepArgvScan.step` over
/// the words, read against the head's `GrepArgvSpec`. Newline words count
/// as positionals.
private func grepCandidates(_ words: [String], head: String) -> SecretPathGuard.OperandScan {
    let spec = GrepArgvSpec.of(head)
    var scan = SecretPathGuard.OperandScan.empty
    var walk = GrepArgvScan()
    for word in words {
        walk.step(word, spec: spec, into: &scan)
    }
    return scan
}

/// Find candidate extraction: path operands before the first predicate word.
///
/// A word starts the predicate section exactly when the legacy test held:
/// every dash-led word (all non-`.positional` grammar cases) plus the bare
/// `(`, `!`, and `;` operands. The `-name`/`-iname`/`-path` literals skip
/// their value, since patterns are not paths, until an `-exec` command reads
/// what they select. The `-exec` command itself scans like any command.
private func findCandidates(_ words: [String], includeMetadata: Bool) -> SecretPathGuard.OperandScan {
    var scan = SecretPathGuard.OperandScan(candidates: [], overflowed: false)
    var beforePredicate = true
    var skipValue = false
    var nameOption: String?
    var exec: [String]?
    var execs = 0
    var names: [(option: String, glob: String)] = []
    var sawRegex = false
    // Global options (`-L`, `-H`, `-D debug`, `-f path`) may precede the
    // paths; they are not the start of the predicates.
    var leadingOptions = true
    var pathValue = false

    func runExec(_ argv: [String]) {
        let inner = SecretPathGuard.argvCandidates(argv.filter { $0 != "{}" }, includeMetadata: includeMetadata)
        if inner.overflowed { scan.overflowed = true }
        if inner.unmodelled { scan.unmodelled = true }
        for (index, candidate) in inner.candidates.enumerated() {
            scan.add(
                candidate,
                expands: index < inner.expands.count ? inner.expands[index] : true,
                matching: index < inner.matching.count ? inner.matching[index] : .shell)
        }
    }

    for word in words {
        // `-exec cat {} +` runs a command on what find selected, up to `;` or `+`.
        if let current = exec {
            if word == ";" || word == "+" || word == "\\;" {
                runExec(current)
                exec = nil
            } else {
                exec = current + [word]
            }
            continue
        }
        // Checked before a pending value: the matching view masks a quoted
        // `-name` value away, leaving `-exec` in its place.
        if SecretPathGuard.findRuns.contains(word) {
            beforePredicate = false
            skipValue = false
            nameOption = nil
            exec = []
            execs += 1
            continue
        }
        if pathValue {
            pathValue = false
            if let candidate = operandCandidate(word) { scan.add(candidate, expands: candidate == word) }
            continue
        }
        if skipValue {
            skipValue = false
            if let option = nameOption { names.append((option, word)) }
            nameOption = nil
            continue
        }
        // Classified lazily so the state machine keeps walking predicate
        // starts and value skips even after the cap: those call sites do not
        // add candidates and must not mask a real dropped operand.
        if leadingOptions, beforePredicate, word.hasPrefix("-"), word.hasPrefix("--") == false {
            if word == "-D" {
                skipValue = true
                continue
            }
            if word == "-f" {
                pathValue = true
                continue
            }
            if ["-H", "-L", "-P", "-E", "-s", "-x", "-d", "-X"].contains(word)
                || (word.hasPrefix("-O") && word.dropFirst(2).allSatisfy(\.isNumber))
            {
                continue
            }
        }
        switch FlagToken.classify(word) {
        case .positional("("), .positional("!"), .positional(";"):
            beforePredicate = false
        case .positional(let operand):
            leadingOptions = false
            if beforePredicate, let candidate = operandCandidate(operand) {
                scan.add(candidate, expands: candidate == operand)
            }
        case .terminator, .loneDash, .long, .shorts, .shortEquals, .dangling:
            beforePredicate = false
            // Match the raw word: exactly the `-name`/`-iname`/`-path`
            // literals take a value, and this skips the String(letters)
            // rebuild `singleDashWord` performs per dash-led word.
            switch word {
            case "-name", "-path", "-wholename", "-iname", "-ipath", "-iwholename":
                skipValue = true
                nameOption = word
            case "-regex", "-iregex":
                // A regex cannot be matched against the catalog here.
                skipValue = true
                sawRegex = true
            default:
                break
            }
        }
    }
    // An unterminated `-exec` is still a command find would refuse; scan it anyway.
    if let current = exec, current.isEmpty == false { runExec(current) }
    if execs > 0 {
        for name in names where SecretPathGuard.findMayRun(on: name, words, runs: execs) {
            scan.add(name.glob, expands: true, matching: name.option.hasPrefix("-i") ? .findNameFolded : .findName)
        }
        // What a regex selects cannot be modelled, so an `-exec` reading it fails closed.
        if sawRegex { scan.unmodelled = true }
    }
    return scan
}

/// `man` reads the file named by `-l`, or by an operand holding a `/`; the
/// operands scan as for any command. `-P`/`--pager` and `-H`/`--html` run a
/// command: a plain command name reads nothing, anything else (a quoted
/// `cat .env`, whose spaces the matching view has already flattened) cannot
/// be analysed and fails closed.
private func manCandidates(_ words: [String]) -> SecretPathGuard.OperandScan {
    var scan = otherCandidates(words)
    // Without `-l`, an operand is a page name unless it holds a `/`.
    // An attached pager (`--pager='cat .env'`) arrives with its quotes dropped,
    // so its arguments look like operands: keep every operand then.
    let readsFiles = words.contains { word in
        word == "--local-file" || word.hasPrefix("--pager=") || word.hasPrefix("--html=")
            || (word.hasPrefix("-") && word.hasPrefix("--") == false && word.contains(where: { "lPH".contains($0) }))
    }
    if readsFiles == false {
        let kept = zip(scan.candidates, zip(scan.expands, scan.matching)).filter { $0.0.contains("/") }
        scan.candidates = kept.map(\.0)
        scan.expands = kept.map(\.1.0)
        scan.matching = kept.map(\.1.1)
    }
    func isPlainCommandName(_ value: String) -> Bool { SecretPathGuard.isPlainCommandName(value) }
    var commandPending = false
    for word in words {
        if commandPending {
            commandPending = false
            if isPlainCommandName(word) == false { scan.unmodelled = true }
            continue
        }
        if word == "--" { break }
        if word == "-P" || word == "--pager" || word == "-H" || word == "--html" {
            commandPending = true
        } else if word.hasPrefix("--") {
            for option in ["--pager=", "--html="] where word.hasPrefix(option) {
                if isPlainCommandName(String(word.dropFirst(option.count))) == false { scan.unmodelled = true }
            }
        } else if word.hasPrefix("-"), word.dropFirst().contains(where: { $0 == "P" || $0 == "H" }) {
            // `-Pcat`: an attached value; a letter run (`-aP`) takes its value
            // from the next word, which this reading does not follow.
            let value = word.dropFirst(2)
            if (word.hasPrefix("-P") || word.hasPrefix("-H")), isPlainCommandName(String(value)) {
                continue
            }
            scan.unmodelled = true
        }
    }
    return scan
}

/// Default candidate extraction: every non-flag operand word verbatim. A
/// value taken from `--opt=value` or `-Xvalue` is not shell-expanded.
private func otherCandidates(_ words: [String]) -> SecretPathGuard.OperandScan {
    var scan = SecretPathGuard.OperandScan(candidates: [], overflowed: false)
    for word in words {
        guard let candidate = operandCandidate(word), !candidate.isEmpty else {
            continue
        }
        scan.add(candidate, expands: candidate == word)
    }
    return scan
}
