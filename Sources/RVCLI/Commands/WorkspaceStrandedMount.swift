import ArgumentParser
import Foundation
import RVDomain
import RVIsolation

/// `rv workspace status`, and the words every surface uses for an rv image
/// left mounted over a project with no host and no session record.
extension WorkspaceCommandRun {
    static func status(_ raw: String?) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        let project = try requireProject(raw)
        let attachment = WorkspaceHosts.inspect(project: project)
        // Only "no host" needs the disk scan: every other state has a record.
        let stranded = attachment == .absent ? WorkspaceHosts.strandedMount(over: project) : nil
        let report = statusReport(attachment, strandedMount: stranded) { endpoint in
            switch WorkspaceClient.connect(endpoint) {
            case .failure(let failure):
                return .connectFailed(failure)
            case .success(let client):
                let described = client.describe()
                _ = client.detach()
                return .described(described)
            }
        }
        emit(report.text)
        if report.exitCode != 0 {
            throw ExitCode(report.exitCode)
        }
        #endif
    }

    #if os(macOS)
    /// No host, yet an rv image hides the project: that is a problem, so
    /// it exits 1 like the other states `rv doctor` would flag.
    static func statusReport(
        _ attachment: WorkspaceAttachment,
        strandedMount: StrandedProjectMount?,
        describe: (WorkspaceEndpoint) -> StatusProbe
    ) -> (text: String, exitCode: Int32) {
        if attachment == .absent, let strandedMount {
            return (strandedMountText(strandedMount), statusUnreachableExitCode)
        }
        return statusReport(attachment, describe: describe)
    }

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
