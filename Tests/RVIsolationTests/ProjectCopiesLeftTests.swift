#if os(Linux)
import Foundation
import Glibc
import RVDomain
import Testing
@testable import RVIsolation

/// What uninstall must not delete: every copy still in rv's folder.
@Suite struct ProjectCopiesLeftTests {
    private func withConfiguration(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-copies-left-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    private func makeFolder(_ path: String, in configuration: URL) throws -> String {
        let folder = configuration.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.path
    }

    @Test func namesEveryCopyAndWhoseItIs() throws {
        try withConfiguration { configuration in
            #expect(ProjectCopiesLeft.find(configurationDirectory: configuration).isEmpty)
            let id = try #require(BoxProjectIdentity.id(forCanonicalProject: "/home/me/app")).rawValue
            let kept = try makeFolder("boxes/\(id)/kept-0a1b2c3d4e5f", in: configuration)
            let copy = try makeFolder("boxes/\(id)/copy-aaaaaaaaaaaa", in: configuration)
            let unknown = try makeFolder("boxes/other/kept-bbbbbbbbbbbb", in: configuration)
            // Neither is a copy, and a link is nothing rv made.
            _ = try makeFolder("boxes/\(id)/notes", in: configuration)
            try Data().write(to: configuration.appendingPathComponent("boxes/\(id)/kept-file"))
            try FileManager.default.createSymbolicLink(
                atPath: configuration.path + "/boxes/\(id)/kept-link", withDestinationPath: "/")
            let record = WorkspaceLifecycleRecord(
                kind: .created, workspace: UUID(), originalPath: "/home/me/app", protectedPath: copy,
                volumeDevice: nil, disk: nil, runtime: nil, recordedAt: Date(timeIntervalSince1970: 1))
            guard case .success = WorkspaceLifecycleLog.append(
                record, to: WorkspaceHostLocation.lifecycleLog(in: configuration))
            else {
                Issue.record("could not write the log")
                return
            }

            #expect(ProjectCopiesLeft.find(configurationDirectory: configuration) == [
                ProjectCopyLeft(path: copy, project: "/home/me/app"),
                ProjectCopyLeft(path: kept, project: "/home/me/app"),
                ProjectCopyLeft(path: unknown, project: nil),
            ].sorted { $0.path < $1.path })
        }
    }

    /// Nobody can say that it is empty.
    @Test(.enabled(if: getuid() != 0, "root reads every folder"))
    func aFolderThatCannotBeReadCountsAsWork() throws {
        try withConfiguration { configuration in
            let project = try makeFolder("boxes/project", in: configuration)
            let boxes = configuration.appendingPathComponent("boxes").path
            for closed in [project, boxes] {
                #expect(chmod(closed, 0) == 0)
                #expect(ProjectCopiesLeft.find(configurationDirectory: configuration)
                    == [ProjectCopyLeft(path: closed, project: nil)])
                #expect(chmod(closed, 0o700) == 0)
            }
        }
    }
}
#endif
