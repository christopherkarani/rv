import RVDomain

/// A file a patch typed in a command changes (`apply_patch <<'X'`), and the
/// folder its name is read in. The program is Codex's own: typed on a line
/// of its own it becomes the agent's patch tool, after `cd x &&` it doesn't.
package struct PatchedFile {
    package var file: FileToolAction
    package var folder: WorkingDirectory?

    package static func named(by command: ShellCommand, in context: FilesystemAnalysisContext) -> [PatchedFile] {
        guard command.rawValue.contains("***") else { return [] }
        return named(by: command, running: segmentsRun(by: command, in: context))
    }

    /// `segments` is what the command runs. Its text, not theirs, holds the
    /// patch: a heredoc's lines are no command.
    static func named(by command: ShellCommand, running segments: [FilesystemSegment]) -> [PatchedFile] {
        let patching = segments.filter { patchPrograms.contains($0.verb) }
        guard patching.isEmpty == false else { return [] }
        let files = FileToolAction.patched(by: command.rawValue)
        return patching.flatMap { segment in
            files.map { PatchedFile(file: $0, folder: segment.context.workingDirectory) }
        }
    }
}

let patchPrograms: Set<String> = ["apply_patch", "applypatch"]
