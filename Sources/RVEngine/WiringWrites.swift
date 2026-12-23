import Foundation
import RVDomain

/// Whether a command may write over, take away or lock a file that starts
/// rv's hook or rvd.
///
/// The rule for one path (`protected-path-mutation`) judges the paths a
/// command names. This finds the writes that name none, or whose program rv
/// has no parser for:
/// - what lands in a folder around such a file: `tar -xf x -C ~/.claude`,
///   `cp x/settings.json ~/.claude/`, `cd ~/.claude && cp x/* .`;
/// - what git puts back there: `git --work-tree ~/.claude checkout -f`;
/// - a program given such a file that may write it:
///   `yq -i … ~/.claude/settings.json`, `ed .claude/settings.json`;
/// - names read from the folder: `ls ~/.claude/*.json | xargs rm`;
/// - an agent's own way to switch rv off: `codex features disable hooks`.
///
/// A file whose name says it is another one is no such write
/// (`cp notes.md ~/.claude/commands/`), and neither is a program known only
/// to read (`WiringReaders`).
package struct WiringWrites {
    private let command: ShellCommand
    private let context: FilesystemAnalysisContext
    private let map: WiringMap
    /// The links the command makes to these files or a folder around them,
    /// and where each leads: `x` after `ln -s ~/.claude x`.
    private var links: [(name: String, to: String)] = []
    /// Nothing but a `cd` runs before the segment being read: the disk is
    /// as the probe found it.
    private var isAsFound = true

    private init(_ command: ShellCommand, in context: FilesystemAnalysisContext) {
        // With no home known, one that is nowhere: `~` still spells it.
        let home = context.homeDirectory?.rawValue ?? "/~"
        var context = context
        context.homeDirectory = HomePath(validating: home)
        self.command = command
        self.context = context
        map = WiringMap(home: home)
    }

    /// `context` with no repository root says there is none around its
    /// folder.
    package static func mayHappen(by command: ShellCommand, in context: FilesystemAnalysisContext) -> Bool {
        var writes = WiringWrites(command, in: context)
        guard writes.isNear else { return false }
        let segments = segmentsRun(by: command, in: writes.context)
        for segment in segments {
            if writes.mayWrite(segment) { return true }
            writes.links += writes.linksMade(by: segment)
            writes.isAsFound = writes.isAsFound && segment.verb == "cd"
        }
        return writes.mayBeFed(segments)
    }

    /// Whether `command` names one of these files, wherever in its text but
    /// among what a reader is given (`cat f | python3 -m json.tool`): for a
    /// program rv cannot read, which may write what it names.
    static func areNamed(in command: ShellCommand, _ context: FilesystemAnalysisContext) -> Bool {
        let writes = WiringWrites(command, in: context)
        guard writes.isNear else { return false }
        let named = writes.words(command.rawValue, naming: writes.context).count
        guard named > 0 else { return false }
        let read = segmentsRun(by: command, in: writes.context).flatMap(\.wordsOnlyRead)
        return named > read.map { writes.words($0, naming: writes.context).count }.reduce(0, +)
    }

    /// Most commands run in a project and say nothing of home: those are
    /// not read a second time.
    private var isNear: Bool {
        if let folder = context.workingDirectory?.rawValue, map.isAbove(folder) || map.holdsSettings(folder) { return true }
        let text = foldedPathComponent(command.rawValue)
        return Self.waysThere.contains(where: text.contains)
            || context.homeDirectory.map { text.contains(foldedPathComponent($0.rawValue)) } ?? false
    }

    /// Home, a folder up, a bare `cd`, the root, and the folders of these
    /// files.
    private static let waysThere = ["~", "HOME", "home", "..", "cd", " / "].map(foldedPathComponent)
        + Set(RVWiringPaths.hostSettingsShapes.compactMap(\.first)).map(foldedPathComponent) + hookSwitchers

    // MARK: One command

    private func mayWrite(_ segment: FilesystemSegment) -> Bool {
        if segment.switchesHookOff || mayWrite(CommandLosses(segment), by: segment) { return true }
        if readsPatch(segment), patchedNames.contains(where: { names($0, in: segment.context) }) { return true }
        if let action = segment.action, segment.makesOnlyNew == false, mayChange(action) { return true }
        if let fed = segment.fedCommand, mayWrite(fed) { return true }
        if segment.scriptedLines.contains(where: { Self.mayHappen(by: $0, in: segment.context) }) { return true }
        if let call = GitCall(segment) { return mayWrite(call) }
        if hasFilesystemParser(segment.verb) { return mayWriteUnparsed(segment) }
        if ownerPrograms.contains(segment.verb) { return CommandLosses.braced(places(segment)).contains { isWiring($0, orAbove: true) } }
        if let folder = segment.filledFolder,
            paths(classifyFilesystemTarget(folder, context: segment.context)).contains(where: map.mayTakeAnything)
        {
            return true
        }
        let written = segment.wordsMayBeWritten()
        if written.isEmpty == false, let search = segment.runBy {
            // `find ~/.claude -exec yq -i … {} +`, whatever it finds.
            return CommandLosses.braced(folders(search, in: segment)).contains { isWiring($0, orAbove: true) }
        }
        return written.contains { names($0, in: segment.context) }
    }

    /// Writes that lose nothing (`>> f`) or that rv can't place
    /// (`> ~/.claude/$F`), and what a move takes away.
    private func mayChange(_ action: FilesystemAction) -> Bool {
        let targets = CommandLosses.braced(action.targets)
        return switch action {
        case .read: false
        case .chmod, .delete: targets.contains { isWiring($0, orAbove: true) }
        case .move(let sources, _):
            targets.contains { isWiring($0, orAbove: false) }
                || CommandLosses.braced(sources).contains { isWiring($0, orAbove: true) }
        case .overwrite, .create: targets.contains { isWiring($0, orAbove: false) }
        }
    }

    /// `mv ~/.claude{,.old}`, one word to the parser, and a file sqlite3's
    /// own commands write.
    private func mayWriteUnparsed(_ segment: FilesystemSegment) -> Bool {
        switch segment.verb {
        case "mv": CommandLosses.braced(places(segment)).dropLast().contains { isWiring($0, orAbove: true) }
        case "sqlite3": segment.operands.contains { $0.hasPrefix(".") && names($0, in: segment.context) }
        default: false
        }
    }

    private func places(_ segment: FilesystemSegment) -> [FilesystemTarget] {
        segment.operands.map { classifyFilesystemTarget($0, context: segment.context) }
    }

    /// What a `find` looks through, down to the names it looks for.
    private func folders(_ search: FindSearch, in segment: FilesystemSegment) -> [FilesystemTarget] {
        search.folders.map { search.narrowed(classifyFilesystemTarget($0, context: segment.context), in: segment.context) }
    }

    private func mayWrite(_ losses: CommandLosses, by segment: FilesystemSegment) -> Bool {
        losses.deleted.contains { isWiring($0, orAbove: true) }
            || losses.landings.contains { landing in
                paths(landing.target).contains { map.names($0) || mayFill($0, landing, by: segment) }
            }
    }

    private func isWiring(_ target: FilesystemTarget, orAbove: Bool) -> Bool {
        paths(target).contains { map.names($0) || (orAbove && map.isAbove($0)) }
    }

    /// Where a target is, links followed and not. Nowhere, when a variable
    /// starts it: it may hold a path from anywhere.
    private func paths(_ target: FilesystemTarget) -> Set<String> {
        if ["$", "`"].contains(target.apparent.prefix(1)), isHomeAliasPath(target.apparent) == false { return [] }
        let written = lexicalFilesystemPath(
            target.apparent, workingDirectory: nil, homeDirectory: context.homeDirectory)
        return Set([target.canonical, written].filter { $0.hasPrefix("/") || $0.hasPrefix("~") }.flatMap(followed))
    }

    /// `path`, and where it leads through a link the command made.
    private func followed(_ path: String) -> [String] {
        [path] + links.compactMap { link in
            path == link.name || path.hasPrefix(link.name + "/") ? link.to + path.dropFirst(link.name.count) : nil
        }
    }

    private func linksMade(by segment: FilesystemSegment) -> [(name: String, to: String)] {
        guard segment.verb == "ln", let action = segment.action else { return [] }
        let leading = segment.sources.map(\.canonical).filter { map.names($0) || map.isAbove($0) || map.holdsSettings($0) }
        return leading.flatMap { to in
            action.targets.map(\.canonical).flatMap { [($0, to), ($0 + "/" + Self.lastPart(to), to)] }
        }
    }

    /// Whether some path in `text` is one of these files, read from
    /// `context`'s folder.
    private func names(_ text: String, in context: FilesystemAnalysisContext) -> Bool {
        words(text, naming: context).isEmpty == false
    }

    private func words(_ text: String, naming context: FilesystemAnalysisContext) -> [Substring] {
        text.split(whereSeparator: { wordBreaks.contains($0) }).filter { word in
            (links.isEmpty == false || word.contains("/") || word.contains("."))
                && followed(lexicalFilesystemPath(
                    String(word), workingDirectory: context.workingDirectory, homeDirectory: context.homeDirectory)
                ).contains(where: map.names)
        }
    }

    // MARK: What lands in a folder

    /// Whether what `segment` puts in `folder` may be one of these files.
    private func mayFill(_ folder: String, _ landing: CommandLosses.Landing, by segment: FilesystemSegment) -> Bool {
        let given = names(of: landing, by: segment)
        let takesFolders = segment.copiesFolders
        // A link made in the place of another, which may lead to the folder.
        if segment.replacesLink, map.mayTakeAnything(folder) { return true }
        guard given.isEmpty == false else { return takesFolders ? map.mayTakeAnything(folder) : map.mayTakeAnyFile(folder) }
        return given.contains { source in
            switch Self.landed(source) {
            case .contents(let own):
                // A project's `.claude` in place of another project's.
                map.mayTakeAnything(folder) && (map.isAbove(folder) || own != Self.lastPart(folder))
            case .named(let name):
                (braceExpanded(folder + "/" + name) ?? [folder + "/" + name]).contains {
                    map.names($0) || (takesFolders && map.isAbove($0) && map.mayTakeAnything($0))
                } || (takesFolders && isMissing(landing.target) && name != Self.lastPart(folder) && map.mayTakeAnything(folder))
            }
        }
    }

    /// What lands there, as written. None when rv can't tell; what a `find`
    /// finds goes by the name it looks for.
    private func names(of landing: CommandLosses.Landing, by segment: FilesystemSegment) -> [String] {
        let given = segment.sources.isEmpty ? landing.sources : segment.sources.map(\.apparent)
        guard let search = segment.runBy else { return given }
        return search.name.map { given + [$0] } ?? []
    }

    private enum Landed {
        case named(String)
        /// What is in the folder of this name, not the folder.
        case contents(of: String)
    }

    /// `settings.json` for `x/settings.json`, `host:x/settings.json` and
    /// `https://example.com/settings.json?raw=1`.
    private static func landed(_ source: String) -> Landed {
        var path = Substring(source)
        if let scheme = path.range(of: "://") {
            path = path[scheme.upperBound...].prefix { $0 != "?" && $0 != "#" }
        } else if path.prefix(while: { $0 != "/" }).contains(":") {
            path = path.drop { $0 != ":" }.dropFirst()
        }
        let last = lastPart(String(path))
        // `x/*` too: whatever is in `x`.
        if path.hasSuffix("/") || ["", ".", ".."].contains(last) || last.allSatisfy({ "*?".contains($0) }) {
            return .contents(of: lastPart(collapseFilesystemPath(String(path))))
        }
        return .named(last)
    }

    private static func lastPart(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "" }

    /// The probe found nothing there: a copied folder becomes it.
    private func isMissing(_ target: FilesystemTarget) -> Bool {
        context.fact(for: target.apparent)?.resolution == .lexical
    }

    // MARK: A patch in the command

    private func readsPatch(_ segment: FilesystemSegment) -> Bool {
        switch segment.verb {
        case "patch": true
        case let program where patchPrograms.contains(program): true
        case "git": GitCall(segment).map { ["apply", "am"].contains($0.verb) } ?? false
        default: false
        }
    }

    /// The lines that name a file in the patches the command holds
    /// (`git apply <<'X'`), unified or Codex's own.
    private var patchedNames: [String] {
        command.rawValue.split(whereSeparator: \.isNewline).map(String.init).filter { line in
            ["+++ ", "--- ", "*** ", "rename to ", "copy to "].contains(where: line.hasPrefix)
        }
    }

    // MARK: Git

    /// What git puts back, throws away or is told to write.
    private func mayWrite(_ call: GitCall) -> Bool {
        var call = call
        if let tree = call.workTree ?? workTreeSet {
            call.context.workingDirectory = WorkingDirectory(
                validating: classifyFilesystemTarget(tree, context: call.context).canonical)
        }
        let losses = CommandLosses(call)
        if losses.deleted.contains(where: { isWiring($0, orAbove: true) }) { return true }
        if losses.landings.contains(where: { landing in
            paths(landing.target).contains { folder in
                map.names(folder) || landing.sources.contains { map.names(folder + "/" + Self.lastPart($0)) }
            }
        }) { return true }
        // Of what only reads, the file `--output` names.
        let output = call.rest.firstIndex { $0.hasPrefix("--output") }.map { call.rest[$0...].prefix(2) } ?? []
        let written = gitReaders.contains(call.verb) ? output : call.rest
        if written.contains(where: { names($0, in: call.context) }) { return true }
        guard let folder = call.context.workingDirectory?.rawValue else { return false }
        if (losses.unplaced || call.verb == "am") && map.isAbove(folder) { return true }
        if isNoRepository(folder, for: call) { return false }
        return losses.gitRuns.contains { run in
            rewritten(by: run.action).contains { spec in
                spec == "." ? map.isAbove(folder) || isWholeProject(folder) : isTakenIn(spec, in: folder)
            }
        }
    }

    /// The probe found no repository around `folder`, and nothing on the
    /// line may have made or named one since: git has nothing to put back.
    private func isNoRepository(_ folder: String, for call: GitCall) -> Bool {
        isAsFound && folder == context.workingDirectory?.rawValue && context.repositoryRoot == nil
            && call.namesRepository == false && command.rawValue.contains("GIT_") == false
    }

    /// The pathspecs of the files `action` changes; `.` is every one.
    private func rewritten(by action: GitAction) -> [String] {
        switch action {
        case .discardWorktree(let specs, _), .restore(let specs, .worktree, _), .restore(let specs, .worktreeAndIndex, _):
            specs.map { [".", "./", ":/", ":", ":(top)"].contains($0) ? "." : $0 }
        case .reset(.hard, _), .reset(.merge, _), .reset(.keep, _), .switchBranch(_, force: true),
            .clean(force: true, dryRun: false, _), .stash(.push):
            ["."]
        case .restore, .reset, .switchBranch, .clean, .stash, .createBranch, .deleteBranch, .deleteTag, .deleteRemoteRef,
            .push, .pushUnparsed, .rebase:
            []
        }
    }

    /// A project kept in home itself or in a folder of these files.
    private func isWholeProject(_ folder: String) -> Bool {
        guard let root = context.repositoryRoot?.rawValue, (folder + "/").hasPrefix(root + "/") else { return false }
        return map.isAbove(root)
    }

    /// In a pathspec `*` takes in `/` too.
    private func isTakenIn(_ spec: String, in folder: String) -> Bool {
        let isGlob = spec.contains { "*?[".contains($0) }
        let path = collapseFilesystemPath(folder + (isGlob ? "/**/" : "/") + spec)
        return map.names(path) || map.isAbove(path)
    }

    /// `GIT_WORK_TREE=~/.claude git checkout -f`.
    private var workTreeSet: String? {
        guard let name = command.rawValue.range(of: "GIT_WORK_TREE=") else { return nil }
        return tokenizeFilesystemWords(String(command.rawValue[name.upperBound...])).first
    }

    // MARK: Names read from the folder

    /// A line that lists these files or their folder and writes to what it
    /// lists: `ls ~/.claude/*.json | xargs rm`,
    /// `for f in ~/.claude/*; do sed -i d "$f"; done`.
    private func mayBeFed(_ segments: [FilesystemSegment]) -> Bool {
        let looped = segments.flatMap(\.loopNames)
        let isFed = segments.map { $0.writesWhatItIsFed(looped) }
        return isFed.contains(true) && zip(segments, isFed).contains { ($1 == false || $0.feedsItself) && lists($0) }
    }

    private func lists(_ segment: FilesystemSegment) -> Bool {
        if ["cd", "pushd", "popd"].contains(segment.verb) { return false }
        let named = FindSearch(segment.whole).map { folders($0, in: segment) } ?? places(segment)
        let onlyNames = segment.verb == "ls"
        func isListed(_ path: String) -> Bool { map.names(path) || (onlyNames ? map.holds(path) : map.isAbove(path)) }
        if CommandLosses.braced(named).contains(where: { paths($0).contains(where: isListed) }) { return true }
        guard listers.contains(segment.verb), let folder = segment.context.workingDirectory?.rawValue else { return false }
        return segment.operands.contains { $0.contains("/") } == false && isListed(folder)
    }
}

private let wordBreaks: Set<Character> = [
    " ", "\t", "\n", "\r", "=", ",", ":", ";", "|", "&", "'", "\"", "(", ")", "<", ">", "`",
]

/// Change whose a file is or who may open it.
private let ownerPrograms: Set<String> = ["chown", "chgrp", "chflags", "chattr", "setfacl", "gchown", "gchgrp"]

/// List the folder they run in when they are given no other.
private let listers: Set<String> = ["ls", "find", "fd", "fdfind", "git", "rg", "tree", "du"]
