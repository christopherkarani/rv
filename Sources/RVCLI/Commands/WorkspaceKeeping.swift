import Foundation
import RVDomain
import RVIsolation
import RVPolicy

/// Where a box's changes are until they are in the project. What rv says
/// about a box that did not end well depends on it.
enum WorkspaceKeeping: CaseIterable {
    /// A Mac: a disk image of the box's own, mounted in the project's place.
    case volume
    /// Linux: a copy in rv's folder. The project stays where it is.
    case copy

    static var here: Self {
        #if os(macOS)
        .volume
        #else
        .copy
        #endif
    }

    /// Nothing was done to either.
    var untouched: String {
        switch self {
        case .volume: "volume and saved changes are preserved"
        case .copy: "the box's changes are kept and your project is as it was"
        }
    }

    /// A look changed nothing.
    var unchanged: String {
        switch self {
        case .volume: "did not change the volume or saved tree"
        case .copy: "changed nothing"
        }
    }

    /// After a host died, and nobody has looked since.
    var afterDeath: String {
        switch self {
        case .volume: "run 'rv workspace status', then 'rv workspace start' to reclaim it"
        case .copy: "run 'rv workspace start' to settle it: the box's changes are kept in a folder, not put into the project"
        }
    }

    /// After a host that could not be reached was stopped or had gone.
    var afterStop: String {
        switch self {
        case .volume:
            "the volume and saved changes are preserved; run 'rv workspace leftovers' to see what it left, "
                + "'rv workspace start' to recover the workspace, or 'rv doctor' if the host keeps failing"
        case .copy:
            "the box's changes are kept and are not in your project; run 'rv workspace leftovers' to see where, "
                + "or 'rv doctor' if the host keeps failing"
        }
    }

    /// What the owner agrees to before a blocked workspace is abandoned.
    func abandonQuestion(folder: String) -> (reason: String, sheet: String) {
        let name = DisplayedText.field(URL(fileURLWithPath: folder).lastPathComponent)
        switch self {
        case .volume:
            return (
                "abandon the blocked workspace for \(folder), restoring the saved tree; its unpublished changes leave the project and are kept only in a detached disk image",
                "restore \(name) from its saved copy"
            )
        case .copy:
            return (
                "abandon the blocked workspace for \(folder): what its box had put into the project comes back out, but for files changed since, and the box's work is kept in a folder",
                "take an unfinished box's changes back out of \(name)"
            )
        }
    }

    var statusRefused: String {
        switch self {
        case .volume:
            "refused (peer trust): the workspace host and this rv do not hold the peer-trust roles each other requires; run 'rv doctor' to see which role the manifest does not grant"
        case .copy:
            "refused (peer trust): \(Self.copyHostRefused); run 'rv doctor' to compare the installed builds"
        }
    }

    /// Why a host on Linux and this rv do not trust each other.
    static let copyHostRefused =
        "it does not run the rv-workspace-host installed beside this rv, or this Linux is older than 6.5 and rv can't tell"
}

extension WorkspaceCommandRun {
    static func lines(_ report: WorkspaceAbandonReport, _ keeping: WorkspaceKeeping = .volume) -> String {
        if keeping == .copy { return copyLines(report) }
        var emitted = [
            "abandoned \(report.workspace.uuidString)",
            "restored \(DisplayedText.field(report.originalPath))",
        ]
        emitted.append(report.volumePresent ? "volume discarded" : "volume missing")
        emitted.append("discarded \(report.discardedCount)")
        for relative in report.discarded {
            emitted.append("discarded-path \(DisplayedText.field(relative))")
        }
        emitted.append("retained \(report.retainedCount)")
        for relative in report.retained {
            emitted.append("retained-path \(DisplayedText.field(relative))")
        }
        if report.uncomparedCount > 0 {
            emitted.append("uncompared \(report.uncomparedCount)")
        }
        if report.buildOutput.isEmpty == false {  // build folders the box made: gone with the volume
            emitted.append("build-output \(report.buildOutput.count)")
            emitted += report.buildOutput.map { "build-output-path \(DisplayedText.field($0))" }
        }
        if report.truncated {
            emitted.append("truncated")
        }
        if let image = report.retainedImage { emitted += retainedImageLines(image) }
        let earlier = report.earlierVersions.map(DisplayedText.field)
        emitted += [earlier].compactMap(\.self).map { "earlier versions of files you changed since: \($0)" }
        return emitted.joined(separator: "\n")
    }

    /// Linux: nothing is discarded. The files the project does not have are
    /// in the kept copy.
    private static func copyLines(_ report: WorkspaceAbandonReport) -> String {
        var emitted = [
            "abandoned \(report.workspace.uuidString)",
            "project \(DisplayedText.field(report.originalPath))",
            "not-in-project \(report.discardedCount)",
        ]
        emitted += report.discarded.map { "not-in-project-path \(DisplayedText.field($0))" }
        if report.truncated { emitted.append("truncated") }
        if let copy = report.retainedImage { emitted += retainedImageLines(copy, .copy) }
        if report.volumePresent == false { emitted.append("the box's copy was already gone") }
        if let earlier = report.earlierVersions {
            emitted.append("earlier versions of files you changed since: \(DisplayedText.field(earlier))")
        }
        return emitted.joined(separator: "\n")
    }

    /// Where the unpublished volume's image was kept and how to get files
    /// out of it. Shared by close and abandon.
    static func retainedImageLines(_ retainedImage: String, _ keeping: WorkspaceKeeping = .volume) -> [String] {
        let image = DisplayedText.field(retainedImage)
        if keeping == .copy {
            return [
                "the agent's work is kept in \(image)",
                "recover: copy what you need out of that folder",
                "remove: rm -r \(image)",
            ]
        }
        return [
            "the agent's work is kept in a disk image that is not mounted: \(image)",
            "recover: hdiutil attach -readonly -nobrowse \(image), copy out what you need, then hdiutil detach the device it prints",
            "remove: rm \(image)",
        ]
    }

    /// `.failed` from `abandonLocked` can land after `recoveryBegan`, child
    /// teardown, unmount, restore, or owned-file cleanup. Those steps are
    /// idempotent, so the next action is status, then retry. "Nothing was
    /// changed" is reserved for `.refused`.
    static func abandonFailedText(
        _ reason: WorkspaceRecoveryBlock.Reason?, _ keeping: WorkspaceKeeping = .volume
    ) -> String {
        let head = reason.map { "abandon stopped: \($0.rawValue)" } ?? "abandon failed"
        if keeping == .copy {
            return head + ": abandon stopped before it finished, and what it did stays done;"
                + " run 'rv workspace status', then retry 'rv workspace abandon' (steps are idempotent)"
        }
        return head + ": abandon stopped before it finished; the workspace may already be mid-abandon"
            + " (journal recoveryBegan, child teardown, unmount, restore, or owned-file cleanup);"
            + " run 'rv workspace status', then retry 'rv workspace abandon' (steps are idempotent)"
    }

    /// Abandon is legal only for `publicationConflict` and `missingVolume`
    /// (`WorkspaceRecovery.abandonPhaseRefusal`). Every other block refuses.
    static func blockedRecoveryText(
        _ reason: WorkspaceRecoveryBlock.Reason, _ keeping: WorkspaceKeeping = .volume
    ) -> String {
        switch reason {
        case .publicationConflict where keeping == .copy:
            return "recovery blocked: publicationConflict: a box was cut off while its changes went into this project, and"
                + " one of those files has changed since; run 'rv workspace abandon' to take the others back out"
                + " (the files you changed stay, and the box's work is kept in a folder), or 'rv workspace status' for state"
        case .missingVolume where keeping == .copy:
            return "recovery blocked: missingVolume: the box's copy of this project is gone and the project is as it was;"
                + " run 'rv workspace abandon' to forget the box, or 'rv workspace status' for state"
        case .publicationConflict:
            return "recovery blocked: publicationConflict: run 'rv workspace status' for state,"
                + " or 'rv workspace abandon' to restore the saved tree and keep the volume as a detached disk image"
        case .missingVolume:
            return "recovery blocked: missingVolume: the volume is already absent (for example after a logout or reboot) and the saved tree is untouched;"
                + " its disk image can still hold unpublished work: run 'rv workspace abandon' to restore the saved tree and keep that image"
                + " (it prints the image path and the hdiutil command to copy files out), or 'rv workspace status' for state"
        case .tornLog, .corrupt, .ambiguousOwnership, .ambiguousSavedTree, .unprovenProcess, .unrelatedMount:
            return "recovery blocked: \(reason.rawValue): abandon will refuse;"
                + " run 'rv workspace status' and 'rv doctor' for state"
        }
    }

    #if os(Linux)
    /// The copies with a box's work in them, without those of boxes that are
    /// open now.
    static func unlandedCopies() -> [ProjectCopyLeft] {
        guard let configuration = HomeDirectory.processConfigDirectory() else { return [] }
        return ProjectCopiesLeft.find(configurationDirectory: configuration).filter { copy in
            guard copy.isKept == false, let project = copy.project else { return true }
            if case .live = WorkspaceHosts.inspect(project: project) { return false }
            return true
        }
    }

    static func leftoverReport(sessions: [WorkspaceLeftover], copies: [ProjectCopyLeft]) -> String {
        var lines = sessionLines(
            sessions,
            next: "start the project to settle it (its changes are kept, not put into the project), "
                + "or `rv workspace abandon --workspace <path>` when blocked")
        if copies.isEmpty {
            lines.append("no copies with a box's work")
        } else {
            lines.append("copies with a box's work: \(copies.count)")
            lines += copies.map { copy in
                let project = copy.project.map(DisplayedText.field) ?? "a project rv has no record of"
                return "  \(DisplayedText.field(copy.path))  from \(project)"
            }
            lines.append("  copy out what you need, then delete them")
        }
        return lines.joined(separator: "\n")
    }
    #endif
}
