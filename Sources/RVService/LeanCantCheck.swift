import Foundation
import RVDomain
import RVEngine
import RVUndo

extension LeanStops {
    /// The folder a copy of the project is kept in before a command rv
    /// cannot read runs (`GatedEvaluate.leanPosture`): where the command
    /// starts, or the one literal `cd` it opens with. Nil, and no project
    /// copy is tried, when it moves anywhere else (`cd`, `pushd`, `git -C`,
    /// `GIT_DIR`), or that folder is in no git repository: the copy would
    /// miss what it changes, or keep nothing.
    static func unreadPlace(_ command: String, cwd: WorkingDirectory, home: HomePath?) -> WorkingDirectory? {
        var place = cwd.rawValue
        var rest = Substring(command)
        if let opening = leadingCD(command) {
            guard let resolved = resolveFolder(opening.folder, cwd: cwd.rawValue, home: home?.rawValue) else { return nil }
            place = resolved
            rest = command[opening.end...]
        }
        let moves = #"\b(?:cd|pushd|popd|chdir)\b|(?:^|\s)-C\s|--git-dir|--work-tree|GIT_DIR|GIT_WORK_TREE|CDPATH"#
        guard String(rest).hasMatch(ofPattern: moves) == false,
              let folder = WorkingDirectory(validating: place),
              UndoRepository.isOutsideEveryRepository(folder.rawValue) == false
        else { return nil }
        return folder
    }

    /// `cd FOLDER` as the command's first step (`cd x;`, `cd x &&`, `cd x
    /// || exit 1;`, a newline), with where the rest begins.
    private static func leadingCD(_ command: String) -> (folder: String, end: String.Index)? {
        let pattern = #"^\s*cd\s+([^\s;&|()<>`$*?\[\]{}]+)\s*(?:\|\|\s*exit(?:\s+\d+)?\s*)?(?:;|&&|\n)"#
        guard let match = command.firstRange(ofPattern: pattern) else { return nil }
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

    /// The unsaved tracked and untracked work of the repository `cwd` is
    /// in, with the ignored files `command` may change (`UnreadWrites`),
    /// read under each name it may give its program (`readings`) too. The
    /// copy is best effort (`UndoHookPoint.keepFirst`): what it misses
    /// never stops the command.
    static func projectCopies(
        _ cwd: WorkingDirectory, for command: String, readings: [ShellCommand]
    ) -> [CopyFirst] {
        let project = project(cwd)
        let writes = readings.reduce(UnreadWriteScan.writes(in: command, project: project)) {
            $0.joined(with: UnreadWriteScan.writes(in: $1.rawValue, project: project))
        }
        return [UndoTarget.gitWorkingTree, .gitUntracked].map {
            CopyFirst(cwd: cwd.rawValue, target: $0, unread: writes)
        }
    }

    /// The repository `place` is in, as the write scan reads paths against it.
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

    /// `raw` split for its shell parts (`shellPartsView`).
    static func segmentsView(_ raw: String) -> String {
        shellPartsView(raw)
    }
}
