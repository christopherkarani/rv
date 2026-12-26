import RVDomain
import Foundation

/// Pure filesystem classifier. Unknown or unsupported syntax is `.unknown`.
/// Moving, deleting or chmod-ing a directory that holds rv's wiring
/// (`~/.claude`, `~/.local/bin`, `~/Library/LaunchAgents`) unhooks rv as
/// surely as editing the file inside: protected, like the file.
private func protectingWiringAncestor(
    _ target: FilesystemTarget,
    context: FilesystemAnalysisContext
) -> FilesystemTarget {
    guard target.protectedMatch == nil, let home = context.homeDirectory?.rawValue else { return target }
    let lexical = lexicalFilesystemPath(
        target.apparent, workingDirectory: context.workingDirectory, homeDirectory: context.homeDirectory
    )
    guard [target.canonical, lexical].contains(where: { RVWiringPaths.matchesAncestor($0, home: home) })
    else { return target }
    var protected = target
    protected.scope = .protectedPath(rvWiringMatch)
    return protected
}

/// Deleting the repository root throws away the whole project, `.git`
/// included, however it is spelled: `rm -rf .` from the root, the full
/// absolute path, `~/code/app`, `../app` or a symlink that resolves to it.
/// The delete classifies as a protected mutation (`repository-root`), like
/// a delete inside `.git`. Deletes below the root keep their scope.
private func protectingRepositoryRoot(
    _ target: FilesystemTarget,
    context: FilesystemAnalysisContext
) -> FilesystemTarget {
    guard target.protectedMatch == nil, let root = context.repositoryRoot?.rawValue else { return target }
    let lexical = lexicalFilesystemPath(
        target.apparent, workingDirectory: context.workingDirectory, homeDirectory: context.homeDirectory
    )
    let rootPath = withoutPrivatePrefix(collapseFilesystemPath(root).lowercased())
    let isRoot: (String) -> Bool = { withoutPrivatePrefix(collapseFilesystemPath($0).lowercased()) == rootPath }
    // `rm link` removes the link, not the folder it points at: a last
    // component that is a symlink to the root is the root only when the
    // operand goes through it (`link/`, `link/.`). A symlink earlier in the
    // path (`~/code -> /Volumes/x/code`, macOS `/tmp`) keeps the last name,
    // so a changed last name is read as the link itself.
    let lastName: (String) -> String = { $0.split(separator: "/").last.map { $0.lowercased() } ?? "" }
    let namesLinkItself = target.followedSymlink
        && operandGoesThroughLastComponent(target.apparent) == false
        && lastName(target.canonical) != lastName(lexical)
    guard isRoot(lexical) || (namesLinkItself == false && isRoot(target.canonical)) else { return target }
    var protected = target
    protected.scope = .protectedPath(repositoryRootMatch)
    return protected
}

/// `/private/tmp/x` → `/tmp/x`, `/private/var/x` → `/var/x`.
private func withoutPrivatePrefix(_ path: String) -> String {
    for prefix in ["/private/tmp", "/private/var"] where path == prefix || path.hasPrefix(prefix + "/") {
        return String(path.dropFirst("/private".count))
    }
    return path
}

/// Whether the operand's last component is followed by the command (a
/// trailing `/`, `.` or `..`) rather than acted on as a name.
private func operandGoesThroughLastComponent(_ apparent: String) -> Bool {
    if apparent.hasSuffix("/") { return true }
    let last = apparent.split(separator: "/").last.map(String.init) ?? apparent
    return last == "." || last == ".."
}

public func analyzeFilesystem(
    _ command: ExecutingCommand,
    context: FilesystemAnalysisContext = .empty
) -> SemanticAnalysis {
    let view = ShellPipeline.analysisView(of: command.rawValue)
    if view.isEmpty { return .unknown }
    guard let single = singleEffectiveSegment(view) else { return .unknown }
    let tokens = tokenizeFilesystemWords(single)
    guard let parsed = parseFilesystemCommand(tokens) else {
        // C-F7 (single): an unnameable verb fails closed, mirroring the
        // chain path, instead of returning unknown → allow. This also
        // closes the pre-existing gap for dynamic-head singles (`$CMD -o
        // /outside` parsed nothing and allowed).
        if let head = tokens.first,
            isDynamicToken(head) || isGlobBraceHead(head),
            possibleCommandWords(ShellCommand(rawValue: command.rawValue)).map({ $0.contains(head) }) != false,
            let outside = dynamicOutsideTarget(head, context: context, head: true)
        {
            return .filesystem(.overwrite(targets: [outside]))
        }
        return .unknown
    }
    guard let action = filesystemAction(parsed: parsed, context: context) else {
        return .unknown
    }
    return .filesystem(claimDynamicVerb(
        action, tokens: tokens, context: context,
        commandWords: possibleCommandWords(ShellCommand(rawValue: command.rawValue))))
}

/// Parses every chain segment as a filesystem command, in order.
/// Unparseable (non-filesystem, unknown-syntax) segments are skipped: pack
/// patterns still cover the full text, and the policy stage evaluates each
/// parsed action. Dynamic segments parse too: static paths classify
/// normally and dynamic mutation paths fail closed as outside. Used by the
/// apply stage so a benign prefix cannot hide a risky later segment
/// (Step 8B §24).
///
/// `commandWords` (`possibleCommandWords`) bounds that fail-closed read:
/// a dynamic head that is no word the shell may run is a piece of a quoted
/// word the view split, not a command. Nil: every head counts.
func parseFilesystemSegments(
    _ view: ChainSegmentView,
    context: FilesystemAnalysisContext,
    assignmentValues: [String] = [],
    commandWords: Set<String>? = nil
) -> [FilesystemAction] {
    readFilesystemSegments(
        view.readings, context: context, assignmentValues: assignmentValues, commandWords: commandWords
    ).compactMap(\.action)
}

/// One chain segment read as a filesystem command: its action, and what the
/// action leaves out.
struct FilesystemSegment {
    /// Nil when no parser claims the segment (another program, an option
    /// its parser does not know).
    var action: FilesystemAction?
    /// The segment as written: `sudo find . -exec rm {} +`.
    var whole: String
    /// Its words, its wrappers peeled: `rm`, `.`.
    var words: [String]
    /// What a copy, link or sync puts at its destination
    /// (`ParsedFilesystemCommand.sources`), placed in the segment's folder.
    var sources: [FilesystemTarget] = []
    /// The folder the segment runs in, for reading more of its words.
    var context: FilesystemAnalysisContext

    /// The program it runs (`filesystemVerb`).
    var verb: String { words.first.map(filesystemVerb) ?? "" }
}

/// Every chain segment of `texts`, in order, with the action
/// `parseFilesystemSegments` reads from it: once for each folder the `cd`,
/// `pushd` and `popd` before it may leave (`FolderFlow`), so `cd /tmp &&
/// touch evil` resolves `evil` outside. Each text starts where the command
/// does.
func readFilesystemSegments(
    _ texts: [String],
    context: FilesystemAnalysisContext,
    assignmentValues: [String] = [],
    commandWords: Set<String>? = nil
) -> [FilesystemSegment] {
    var program = FolderProgram(assignmentValues: assignmentValues)
    let trees = texts.map { program.tree(of: $0) }
    let start = DirectoryTracker(working: context.workingDirectory?.rawValue, home: context.homeDirectory?.rawValue)
    func placed(_ folder: String?) -> FilesystemAnalysisContext {
        var placed = context
        placed.workingDirectory = folder.flatMap(WorkingDirectory.init(validating:))
        return placed
    }
    let folders = FolderFlow.folders(
        of: trees, count: program.commands.count, moves: program.moves, from: start
    ) { folder, state in
        classifyFilesystemTarget(folder, context: placed(state.working)).canonical
    }
    return zip(program.commands, folders).flatMap { command, states in
        var seen: Set<String?> = []
        return states.filter { seen.insert($0.working).inserted }.map {
            filesystemSegment(
                command.words, whole: command.whole, context: placed($0.working), commandWords: commandWords)
        }
    }
}

/// The commands of a text, numbered in order, and the tree they run in.
private struct FolderProgram {
    typealias Tree = SegmentTree<FolderCommand>

    /// Top-level values were already rewritten to `VALUE ; TAIL` by matching,
    /// so a bare `$(...)` segment is textually identical whether it was a
    /// VALUE or a typed standalone (whose output re-executes — genuinely
    /// C-F7). The threaded budget tells them apart: each collected value
    /// excuses at most one bare segment, inners already being siblings.
    var assignmentValues: [String]
    /// Each as written, and its words with its wrappers peeled.
    private(set) var commands: [(whole: String, words: [String])] = []
    /// Whether one may run in another folder than the text starts in.
    private(set) var moves = false

    init(assignmentValues: [String]) { self.assignmentValues = assignmentValues }

    mutating func tree(of text: String) -> Tree {
        Tree(text) { piece in
            // Inner/grouping prefixes never passed through matching, so their
            // provenance is intact: a substitution-carrying VALUE is not a
            // command and only its inners evaluate (M-24).
            let (values, tail) = ShellPipeline.splitAssignmentPrefixValues(piece)
            let run = values.map { value in
                var isValue = true
                return Tree(value) { inner in
                    defer { isValue = false }
                    return isValue ? .nothing : peeling(inner)
                }.list
            }
            return .assigned(values: run, Tree(tail) { peeling($0) }.list)
        }
    }

    private mutating func peeling(_ whole: String) -> FolderCommand {
        guard let unwrapped = peeledWrappers(whole) else { return program(whole, whole: whole) }
        if unwrapped.workingDirectory != nil { moves = true }
        return .wrapped(
            Tree(unwrapped.command.rawValue) { program($0, whole: whole) }.list,
            inOwnShell: unwrapped.layers.contains { $0 != .command },
            folder: unwrapped.workingDirectory?.rawValue)
    }

    private mutating func program(_ segment: String, whole: String) -> FolderCommand {
        if isBareSubstitution(segment),
            let match = assignmentValues.firstIndex(where: { assignmentValueMatches($0, segment) })
        {
            assignmentValues.remove(at: match)
            return .nothing
        }
        let words = tokenizeFilesystemWords(segment)
        commands.append((whole, words))
        // A trap's code may move it.
        moves = moves || words.first == "trap" || DirectoryTracker.moves(afterRedirects(words))
        return .program(commands.count - 1, words: words)
    }
}

/// One command's words, read in `context`'s folder.
func filesystemSegment(
    _ words: [String], whole: String, context: FilesystemAnalysisContext, commandWords: Set<String>? = nil
) -> FilesystemSegment {
    if let parsed = parseFilesystemCommand(words), let action = filesystemAction(parsed: parsed, context: context) {
        return FilesystemSegment(
            action: claimDynamicVerb(action, tokens: words, context: context, commandWords: commandWords),
            whole: whole, words: words,
            sources: parsed.sources.map { classifyFilesystemTarget($0, context: context) },
            context: context)
    }
    if let head = words.first,
        isDynamicToken(head) || isGlobBraceHead(head),
        commandWords?.contains(head) != false,
        let outside = dynamicOutsideTarget(head, context: context, head: true)
    {
        // C-F7: a dynamic argv0 (`$(...)`, backticks, `$VAR`) hides the
        // verb itself, so no parser can claim the segment. Glob/brace
        // heads (`[c]url`, `{curl,}`) hide it the same way. The
        // operation cannot be established — fail closed as an outside
        // overwrite (Step 8B §10) rather than skipping into unknown →
        // allow. Home-alias heads (`$HOME/bin/tool`) expand lexically
        // and stay unclaimed via isDynamicToken. Backslash-only heads
        // never reach here unrecognized: dispatch unescapes pairs first.
        return FilesystemSegment(
            action: .overwrite(targets: [outside]), whole: whole, words: words, context: context)
    }
    return FilesystemSegment(action: nil, whole: whole, words: words, context: context)
}

/// Every command `command` runs (its literals written in place), each read
/// in the folder the `cd`s before it leave: those of a chain, of a payload
/// rv can read (`sh -c`, `eval`, `sudo`, `perl -i`) and of a substitution.
func segmentsRun(by command: ShellCommand, in context: FilesystemAnalysisContext) -> [FilesystemSegment] {
    var segments = segmentsRun(by: command.rawValue, in: context)
    // The segments hold what `$( )` runs, not what backticks run.
    if command.rawValue.contains("`") {
        for hidden in hiddenCommands(of: command)?.commands ?? [] {
            segments += segmentsRun(by: hidden.rawValue, in: context)
        }
    }
    return segments
}

private func segmentsRun(by text: String, in context: FilesystemAnalysisContext) -> [FilesystemSegment] {
    var read: [ReadEval] = []
    return segmentsRun(by: text, in: context, nested: 0, read: &read)
}

/// The words of an `eval` already read, where, and how deep inside others.
private struct ReadEval {
    var text: String
    var folder: WorkingDirectory?
    var nested: Int
}

private func segmentsRun(
    by text: String, in context: FilesystemAnalysisContext, nested: Int, read: inout [ReadEval]
) -> [FilesystemSegment] {
    // The text as written, not the view the packs match: there a quoted
    // name with a space is two words. The lines a heredoc feeds as data
    // are no commands.
    var segments: [FilesystemSegment] = []
    for segment in readFilesystemSegments([maskNonExecutingHeredocBodies(text)], context: context) {
        guard segment.words.first == "eval", nested < maxNestedEvals else {
            segments.append(segment)
            continue
        }
        let inner = segment.words.dropFirst().joined(separator: " ")
        // `eval $(eval $(…))` meets each inner eval twice, in the words and
        // in the substitution: read again, the work would double per level.
        let folder = segment.context.workingDirectory
        guard read.contains(where: { $0.nested <= nested && $0.folder == folder && $0.text == inner }) == false
        else { continue }
        read.append(ReadEval(text: inner, folder: folder, nested: nested))
        segments += segmentsRun(by: inner, in: segment.context, nested: nested + 1, read: &read)
    }
    return segments
}

private let maxNestedEvals = 4

private func filesystemAction(
    parsed: ParsedFilesystemCommand,
    context: FilesystemAnalysisContext
) -> FilesystemAction? {
    // Dynamic-blind reads stay unclaimed: `cat $f` cannot resolve its target
    // and static outside-reads already allow, so claiming would only add
    // noise. Mutations below fail closed instead.
    if parsed.operation == .read, parsed.paths.contains(where: isDynamicToken) {
        return nil
    }
    var targets = parsed.paths.map {
        dynamicOutsideTarget($0, context: context)
            ?? classifyFilesystemTarget($0, context: context)
    }
    if [.delete, .move, .chmod].contains(parsed.operation) {
        targets = targets.map { protectingWiringAncestor($0, context: context) }
    }
    if parsed.operation == .delete {
        targets = targets.map { protectingRepositoryRoot($0, context: context) }
    }
    switch parsed.operation {
    case .delete:
        return .delete(targets: targets, recursive: parsed.recursive, force: parsed.force)
    case .move:
        guard let destination = targets.last, targets.count >= 2 else {
            return nil
        }
        return .move(sources: Array(targets.dropLast()), destination: destination)
    case .overwrite:
        return .overwrite(targets: targets)
    case .chmod:
        return .chmod(targets: targets, mode: parsed.mode, recursive: parsed.recursive)
    case .create:
        return .create(targets: targets)
    case .read:
        return .read(targets: targets)
    }
}

public func analyzeFilesystem(
    _ command: ShellCommand,
    context: FilesystemAnalysisContext = .empty
) -> SemanticAnalysis {
    analyzeFilesystem(ExecutingCommand(rawValue: command.rawValue), context: context)
}

/// Apparent path operands for a parseable filesystem command. Empty if unsupported.
public func filesystemApparentPaths(_ command: ShellCommand) -> [String] {
    let view = ShellPipeline.analysisView(of: command.rawValue)
    if view.isEmpty { return [] }
    guard let single = singleEffectiveSegment(view) else { return [] }
    let tokens = tokenizeFilesystemWords(single)
    let paths = parseFilesystemCommand(tokens)?.paths ?? []
    return paths.filter { isDynamicToken($0) == false }
}

private func isDynamicToken(_ token: String) -> Bool {
    // Home aliases contain `$` but are expanded lexically, not dynamically.
    // Exempt them so `echo hi > $HOME/.ssh/config` is not treated as unknown.
    if isHomeAliasPath(token) { return false }
    return token.contains("$") || token.contains("`")
}

/// True when `segment` is exactly one substitution span: `$(...)` with the
/// opener closing at the very end, or a single backtick pair. Affixed
/// spans (`pre$(a)post`) and concatenations (`$(a)$(b)`) are not bare.
private func isBareSubstitution(_ segment: String) -> Bool {
    let text = segment.trimmingCharacters(in: .whitespaces)
    if text.hasPrefix("$("), text.hasSuffix(")"), text.count >= 4 {
        var depth = 0
        var quote: Character?
        var index = text.index(text.startIndex, offsetBy: 1)
        while index < text.endIndex {
            let char = text[index]
            if let current = quote {
                if char == current { quote = nil }
            } else if char == "'" || char == "\"" {
                quote = char
            } else if char == "(" {
                depth += 1
            } else if char == ")" {
                depth -= 1
                if depth == 0 {
                    return text.index(after: index) == text.endIndex
                }
            }
            text.formIndex(after: &index)
        }
        return false
    }
    if text.hasPrefix("`"), text.hasSuffix("`"), text.count >= 2 {
        return text.dropFirst().dropLast().contains("`") == false
    }
    return false
}

/// True when budget value `value` excuses bare segment `segment`. Values are
/// collected pre-masking while segments come from the matched view, where a
/// whole-token outer quote layer is stripped (`X="$(a)"` budgets `"$(a)"`
/// for segment `$(a)`); that one layer is tolerated.
private func assignmentValueMatches(_ value: String, _ segment: String) -> Bool {
    if value == segment { return true }
    guard value.count >= 2,
        let first = value.first,
        first == "\"" || first == "'",
        value.last == first
    else {
        return false
    }
    return String(value.dropFirst().dropLast()) == segment
}

/// M-04: a redirect-only parse claims the redirect but says nothing about a
/// dynamic verb (`$CMD > ./inside` parsed as an inside overwrite while the
/// verb itself could be anything). Union the C-F7 outside target into the
/// parsed action so the unknown verb fails closed instead of riding the
/// redirect's verdict. Static heads return the action unchanged.
private func claimDynamicVerb(
    _ action: FilesystemAction,
    tokens: [String],
    context: FilesystemAnalysisContext,
    commandWords: Set<String>? = nil
) -> FilesystemAction {
    guard let head = tokens.first,
        isDynamicToken(head) || isGlobBraceHead(head),
        commandWords?.contains(head) != false,
        let outside = dynamicOutsideTarget(head, context: context, head: true)
    else {
        return action
    }
    switch action {
    case .delete(let targets, let recursive, let force):
        return .delete(targets: targets + [outside], recursive: recursive, force: force)
    case .move(let sources, let destination):
        return .move(sources: sources + [outside], destination: destination)
    case .overwrite(let targets):
        return .overwrite(targets: targets + [outside])
    case .chmod(let targets, let mode, let recursive):
        return .chmod(targets: targets + [outside], mode: mode, recursive: recursive)
    case .create(let targets):
        return .create(targets: targets + [outside])
    case .read(let targets):
        return .read(targets: targets + [outside])
    }
}

/// A dynamic path in a mutation position may expand to anywhere, so it
/// classifies outside the repository and the existing outside-mutation
/// rules fail closed in every world. Static paths return nil and classify
/// normally, so static-outside evidence survives beside dynamic operands
/// (`cp $f /tmp/eve`). Reads never reach here (skipped above). Heads
/// additionally treat glob/brace spellings as dynamic (a verb the parser
/// cannot name); operands never do (`touch *.txt` classifies normally).
private func dynamicOutsideTarget(
    _ apparent: String,
    context: FilesystemAnalysisContext,
    head: Bool = false
) -> FilesystemTarget? {
    guard isDynamicToken(apparent) || (head && isGlobBraceHead(apparent)) else { return nil }
    return FilesystemTarget(
        apparent: apparent,
        canonical: lexicalFilesystemPath(
            apparent,
            workingDirectory: context.workingDirectory,
            homeDirectory: context.homeDirectory
        ),
        scope: .outsideRepository,
        kind: .unknown,
        resolution: .lexical
    )
}

/// Every filesystem action a command's chain performs, each segment read in
/// the directory the straight-line `cd`/`pushd`/`popd` before it leaves
/// (`cd ~ && rm -r Documents` deletes `~/Documents`). The whole-command
/// verdict reports only its first deny; a caller that must vouch for every
/// segment after a `cd` (the lean stop list) reads them all here.
public func directoryTrackedFilesystemActions(
    _ command: ShellCommand,
    context: FilesystemAnalysisContext
) -> [FilesystemAction] {
    let assignmentValues = ShellPipeline.collectTopLevelAssignmentValues(
        ShellPipeline.peelStage(command.rawValue)
    )
    return parseFilesystemSegments(
        chainSegmentView(of: command), context: context, assignmentValues: assignmentValues,
        commandWords: possibleCommandWords(command))
}

/// The folder the straight-line `cd`/`pushd`/`popd` among `segments`
/// leave, each segment applied in order from `workingDirectory`
/// (`DirectoryTracker`). Nil when a move cannot be modelled (a variable,
/// `cd -`, `-P`, `eval`). The caller decides whether the shell reaches
/// the next segment only after every move succeeded (an `&&` chain).
public func directoryAfter(_ segments: [String], workingDirectory: String?, home: String?) -> String? {
    var tracker = DirectoryTracker(working: workingDirectory, home: home)
    for segment in segments {
        tracker.apply(tokens: tokenizeFilesystemWords(segment))
    }
    return tracker.working
}

/// The dynamic or glob command heads of `command` as the chain reader sees
/// them (`$(printf rm)`, `$R`, `[c]url`): the words a fail-closed claim
/// (C-F7) names as its target. A caller that cuts writes must never cut
/// such a claim: it is a program rv cannot name, not a path.
package func dynamicSegmentHeads(_ command: ShellCommand) -> Set<String> {
    let pieces = splitSegments(chainSegmentView(of: command).text).flatMap { piece -> [String] in
        let (values, tail) = ShellPipeline.splitAssignmentPrefixValues(piece)
        return values.flatMap(splitSegments) + splitSegments(tail)
    }
    return Set(pieces.flatMap(peeledSegments).compactMap { segment in
        guard let head = tokenizeFilesystemWords(segment).first,
              isDynamicToken(head) || isGlobBraceHead(head)
        else { return nil }
        return head
    })
}
