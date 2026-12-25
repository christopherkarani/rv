import ArgumentParser
import Foundation
import RVDomain
import RVIsolation

/// `rv workspace status`, and the words every surface uses for an rv image
/// left mounted over a project with no host and no session record.
extension WorkspaceCommandRun {
    static func status(_ raw: String?) throws {
        try requireOpen(.workspaceRun)
        let project = try requireProject(raw)
        let attachment = WorkspaceHosts.inspect(project: project)
        let describe = { (endpoint: WorkspaceEndpoint) -> StatusProbe in
            switch WorkspaceClient.connect(endpoint) {
            case .failure(let failure):
                return .connectFailed(failure)
            case .success(let client):
                let described = client.describe()
                _ = client.detach()
                return .described(described)
            }
        }
        #if os(macOS)
        // Only "no host" needs the disk scan: every other state has a record.
        let stranded = attachment == .absent ? WorkspaceHosts.strandedMount(over: project) : nil
        let report = statusReport(
            attachment, strandedMount: stranded, staleHostPID: WorkspaceHostStaleBuild.stalePID(of:), describe: describe)
        #else
        let report = statusReport(attachment, describe: describe, staleHostPID: WorkspaceHostStaleBuild.stalePID(of:))
        #endif
        emit(report.text)
        if report.exitCode != 0 {
            throw ExitCode(report.exitCode)
        }
    }

    #if os(macOS)
    /// No host, yet an rv image hides the project: that is a problem, so
    /// it exits 1 like the other states `rv doctor` would flag.
    static func statusReport(
        _ attachment: WorkspaceAttachment,
        strandedMount: StrandedProjectMount?,
        staleHostPID: (WorkspaceEndpoint) -> Int32? = { _ in nil },
        describe: (WorkspaceEndpoint) -> StatusProbe
    ) -> (text: String, exitCode: Int32) {
        if attachment == .absent, let strandedMount {
            return (strandedMountText(strandedMount), statusUnreachableExitCode)
        }
        return statusReport(attachment, describe: describe, staleHostPID: staleHostPID)
    }
    #endif

    /// Status for a refused host that runs a build an rv update has since
    /// replaced on disk. Stopping it is the fix; the next start recovers
    /// the project. On Linux stopping it keeps the box's changes out of the
    /// project, so rv does it and says so.
    static func statusStaleHostText(pid: Int32, _ keeping: WorkspaceKeeping = .volume) -> String {
        let head = "refused (stale host): the workspace host (pid \(pid)) is from before your last rv update and still holds this project; "
        switch keeping {
        case .volume:
            return head + "stop it with 'kill \(pid)', then run 'rv workspace start' to recover the project"
        case .copy:
            return head + "this rv can't bring its changes home: 'rv workspace close' stops it and keeps them in a folder"
        }
    }

    /// The pid of the project's live host when it is a build an rv update
    /// has since replaced; nil otherwise. Wording only: never trust or
    /// signal the host because of it.
    static func staleHostPID(project: String) -> Int32? {
        guard case .live(let endpoint) = WorkspaceHosts.inspect(project: project) else { return nil }
        return WorkspaceHostStaleBuild.stalePID(of: endpoint)
    }

    #if os(macOS)
    /// Status and a refused start both print this.
    static func strandedMountText(_ mount: StrandedProjectMount) -> String {
        let image = mount.image
        let device = image.device ?? image.imagePath
        let facts = "image \(DisplayedText.field(image.imagePath)), device \(device)"
        guard mount.restoresOnStart == false else {
            return "stranded mount: a workspace host died while starting and left its rv image mounted over this"
                + " project, hiding the project's own files (\(facts)); run 'rv workspace start' to detach it"
                + " and put the project back"
        }
        return "stranded mount: an rv workspace image is mounted over this project with no workspace host and"
            + " no session record, so the project's own files are hidden under it (\(facts)); its files may be"
            + " parked beside it in a .rv-saved-* folder — run 'rv workspace leftovers' to review, then"
            + " 'hdiutil detach \(device)' (the image file is kept)"
    }
    #endif
}
