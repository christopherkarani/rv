import Foundation
import RVDomain
import RVEngine
import RVUndo

extension LeanStops {
    /// Commands rv cannot read through: a nesting it cannot follow
    /// (`unwrap-limited`: helper functions, `$(…)` heads, scripts written
    /// and run on one line), a head it cannot name (`unresolvedInvocation`:
    /// a sourced helper, `$CMD`), an inline program no judge scored
    /// (`inlineProgramNeedsJudge`: `python3 - <<'EOF'`, `node -e`). On the
    /// lean list these run once rv has kept a copy of the project's unsaved
    /// work, and are logged as would-stops, unless a text scan of the whole
    /// command finds something undo cannot take back (`HardStopScan`:
    /// deletes, dotfiles and keys, rv's own files, secrets leaving, a
    /// download run as code, hidden code, files outside the project, cloud
    /// and database deletes). Chris, 19 Dec 2026: rv works
    /// like the plain scanners here; when it cannot read a command, it scans the text and
    /// runs it unless the scan hits.
    ///
    /// Every other deny, rv's own protection, secrets and whatever the
    /// observe floor holds still stop. A scan that cannot run, or text past
    /// its size cap, is a hit. A line that does not write a program's name
    /// out is scanned under each name too (`EvaluationResult.headReadings`).
    ///
    /// An inline program runs on the same terms as any other text rv cannot
    /// read: the scan alone decides, with no proof that it is tame (Chris,
    /// 21 Dec 2026: "every unread program after a copy").
    ///
    /// `place` is where the copy is kept (`unreadPlace`): a write to
    /// anything outside that repository is a hit.
    static func cantCheck(_ result: EvaluationResult, command: String, place: WorkingDirectory?) -> Bool {
        // Wrappers stacked past the unwrap depth (`env env … ls`) hide the
        // command they wrap on purpose; no agent writes them by accident.
        guard result.analysis.wrappers.count < UnwrapBudget.default.maxDepth else { return false }
        guard isUnread(result.decision) else { return false }
        let project = project(place)
        return HardStopScan.hit(in: command, project: project) == nil
            && result.headReadings.allSatisfy { HardStopScan.hit(in: $0.rawValue, project: project) == nil }
    }

    /// Whether `decision` says only that rv could not read the command.
    static func isUnread(_ decision: Decision) -> Bool {
        switch decision {
        case .allow: false
        case .indeterminate(let reason): cantCheckReasons.contains(reason)
        case .deny(let deny): cantCheckRules.contains(deny.ruleID)
        }
    }

    /// The repository `place` is in, as the scan reads paths against it.
    static func project(_ place: WorkingDirectory?) -> UnreadProject? {
        guard let place, let root = UndoKeeper.repositoryRoot(from: place.rawValue),
              let real = UndoKeeper.realPath(place.rawValue)
        else { return nil }
        let below = real.dropFirst(root.count)
        let spelled = LexicalPath.normalized(place.rawValue)
        // The root as the command may spell it (`/tmp/x` for `/private/tmp/x`).
        let roots = spelled.hasSuffix(below) ? [root, String(spelled.dropLast(below.count))] : [root]
        return UnreadProject(roots: roots, folder: below.split(separator: "/").map(String.init))
    }

    /// The folder an unread run's copy is kept in: where the command starts,
    /// or the one literal `cd` it opens with. Nil, and the command stops,
    /// when it moves anywhere else (`cd`, `pushd`, `git -C`, `GIT_DIR`), or
    /// that folder is in no git repository: the copy would miss what it
    /// changes, or keep nothing.
    static func unreadPlace(_ command: String, cwd: WorkingDirectory, home: HomePath?) -> WorkingDirectory? {
        var place = cwd.rawValue
        var rest = Substring(command)
        if let opening = leadingCD(command) {
            guard let resolved = resolveFolder(opening.folder, cwd: cwd.rawValue, home: home?.rawValue) else { return nil }
            place = resolved
            rest = command[opening.end...]
        }
        let moves = #"\b(?:cd|pushd|popd|chdir)\b|(?:^|\s)-C\s|--git-dir|--work-tree|GIT_DIR|GIT_WORK_TREE|CDPATH"#
        guard rest.range(of: moves, options: .regularExpression) == nil,
              let folder = WorkingDirectory(validating: place),
              UndoRepository.isOutsideEveryRepository(folder.rawValue) == false
        else { return nil }
        return folder
    }

    /// `cd FOLDER` as the command's first step (`cd x;`, `cd x &&`, `cd x
    /// || exit 1;`, a newline), with where the rest begins.
    private static func leadingCD(_ command: String) -> (folder: String, end: String.Index)? {
        let pattern = #"^\s*cd\s+([^\s;&|()<>`$*?\[\]{}]+)\s*(?:\|\|\s*exit(?:\s+\d+)?\s*)?(?:;|&&|\n)"#
        guard let match = command.range(of: pattern, options: .regularExpression) else { return nil }
        let text = command[match]
        guard let folder = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).dropFirst().first
        else { return nil }
        return (String(folder).trimmingCharacters(in: CharacterSet(charactersIn: ";&|")), match.upperBound)
    }

    private static func resolveFolder(_ folder: String, cwd: String, home: String?) -> String? {
        if folder.contains("'") || folder.contains("\"") || folder.contains("\\") { return nil }
        let path: String
        if folder == "~" || folder.hasPrefix("~/") {
            guard let home else { return nil }
            path = home + folder.dropFirst()
        } else if folder.hasPrefix("~") {
            return nil
        } else if folder.hasPrefix("/") {
            path = folder
        } else {
            path = cwd + "/" + folder
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    static let cantCheckReasons: Set<IndeterminateReason> = [.unresolvedInvocation, .inlineProgramNeedsJudge]

    static let cantCheckRules: Set<RuleID> = [BuiltinRule.unwrapLimited.ruleID]

    /// The copies a command rv cannot read through needs before it runs:
    /// the unsaved tracked and untracked work of the repository it starts
    /// in. Nil when `result` is no such stop, or when a part of the command
    /// rv can read, a hidden one included, stops on its own (anything but an
    /// allow, another part rv cannot read, or a plain lean cut).
    static func cantCheckCopies(
        _ result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?, home: HomePath?,
        segmentVerdict: ((ShellCommand) -> EvaluationResult)?
    ) -> [CopyFirst]? {
        guard let cwd, let segmentVerdict, let place = unreadPlace(command.rawValue, cwd: cwd, home: home),
              cantCheck(result, command: command.rawValue, place: place)
        else { return nil }
        guard var parts = segments(of: command), let hidden = hiddenCommands(of: command) else { return nil }
        // A command `$( )` or a heredoc hides is a part too: the verdict
        // names one of them, and another may stop on its own. One the parse
        // could not find is text rv cannot read: the scan decides.
        for hidden in hidden.commands {
            guard let inner = segments(of: hidden) else { return nil }
            parts += [hidden.rawValue] + inner
        }
        for part in parts where part != command.rawValue {
            // A part rv could not scan at all is no proof of anything.
            if part == unscannableSegment || part == "$rv_unscannable" { return nil }
            // Arithmetic rv cannot work out is text it cannot read: it runs
            // on the scan's terms like the rest (Chris, 21 Dec 2026).
            if part == unknownArithmeticSegment || part == "$rv_arithmetic" { continue }
            let read = segmentVerdict(ShellCommand(rawValue: part))
            if case .allow = read.decision { continue }
            if cantCheck(read, command: part, place: place) || isCut(read, command: part, cwd: cwd, home: home) { continue }
            return nil
        }
        return projectCopies(place, for: command.rawValue, readings: result.headReadings)
    }

    private static func segments(of command: ShellCommand) -> [String]? {
        ObserveFloor.catastropheSegments(
            ShellCommand(rawValue: segmentsView(command.rawValue)), inTime: { true })
    }

    /// The unsaved tracked and untracked work of the repository `cwd` is
    /// in, with the ignored files `command` may change (`UnreadWrites`),
    /// read under each name it may give its program (`readings`) too.
    static func projectCopies(
        _ cwd: WorkingDirectory, for command: String, readings: [ShellCommand]
    ) -> [CopyFirst] {
        let project = project(cwd)
        let writes = readings.reduce(HardStopScan.writes(in: command, project: project)) {
            $0.joined(with: HardStopScan.writes(in: $1.rawValue, project: project))
        }
        return [UndoTarget.gitWorkingTree, .gitUntracked].map {
            CopyFirst(cwd: cwd.rawValue, target: $0, unread: writes)
        }
    }

    /// `raw` split for its shell parts (`shellPartsView`).
    static func segmentsView(_ raw: String) -> String {
        shellPartsView(raw)
    }
}
