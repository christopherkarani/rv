import Foundation
import RVDomain

/// A box's private copy that is still in rv's folder, so work in it may not
/// be in the project. Only its owner may delete one.
public struct ProjectCopyLeft: Equatable, Sendable {
    public var path: String
    /// Nil when rv's records don't say whose it is.
    public var project: String?

    /// rv closed the box and kept its copy. Otherwise the box may still be
    /// open.
    public var isKept: Bool { (path as NSString).lastPathComponent.hasPrefix("kept-") }

    public init(path: String, project: String?) {
        self.path = path
        self.project = project
    }
}

public enum ProjectCopiesLeft {
    /// Every copy in `configurationDirectory`, by path. A folder that can't
    /// be read counts as one: nobody can say it is empty. On a Mac a box is a
    /// disk image, and there are none.
    public static func find(configurationDirectory: URL) -> [ProjectCopyLeft] {
        #if os(Linux)
        let manager = FileManager.default
        let boxes = CageImagePlan.folder(configurationDirectory: configurationDirectory).path
        guard (try? manager.attributesOfItem(atPath: boxes)) != nil else { return [] }
        guard let projects = try? manager.contentsOfDirectory(atPath: boxes) else {
            return [ProjectCopyLeft(path: boxes, project: nil)]
        }
        let owners = owners(configurationDirectory: configurationDirectory)
        return projects.flatMap { project -> [ProjectCopyLeft] in
            let folder = boxes + "/" + project
            guard isFolder(folder, manager) else { return [] }
            guard let names = try? manager.contentsOfDirectory(atPath: folder) else {
                return [ProjectCopyLeft(path: folder, project: owners[project])]
            }
            return names.filter {
                ($0.hasPrefix(ProjectCopyBoundary.keptPrefix) || $0.hasPrefix(ProjectCopyBoundary.copyPrefix))
                    && isFolder(folder + "/" + $0, manager)
            }.map { ProjectCopyLeft(path: folder + "/" + $0, project: owners[project]) }
        }.sorted { $0.path < $1.path }
        #else
        []
        #endif
    }

    #if os(Linux)
    /// Project by the name of its folder in `boxes`.
    private static func owners(configurationDirectory: URL) -> [String: String] {
        let log = WorkspaceHostLocation.lifecycleLog(in: configurationDirectory)
        var owners: [String: String] = [:]
        for record in WorkspaceLifecycleLog.records(at: log) {
            guard let id = BoxProjectIdentity.id(forCanonicalProject: record.originalPath) else { continue }
            owners[id.rawValue] = record.originalPath
        }
        return owners
    }

    /// Not through a link: rv makes none here.
    private static func isFolder(_ path: String, _ manager: FileManager) -> Bool {
        (try? manager.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeDirectory
    }
    #endif
}
