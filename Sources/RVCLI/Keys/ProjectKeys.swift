import Foundation
import RVDomain
import RVIsolation
import RVSecrets

/// How the screens read a project's list (`ProjectKeys`, `KeyProjects`).
extension ProjectKeys {
    func summary(_ kept: Set<String>) -> KeysBoard.Project {
        let gone = missing(kept)
        return KeysBoard.Project(
            name: DisplayedText.field(name), ready: keys.count { kept.contains($0.name) || $0.isOptional }, total: keys.count,
            missing: gone.map { DisplayedText.field(KeyBook.service(named: $0.name).title) })
    }
}

extension KeyProjects {
    /// The projects that still have a list, by folder.
    private var listed: [(path: String, project: ProjectKeys)] {
        projects.keys.sorted().compactMap { path in
            let schema = URL(fileURLWithPath: path).appendingPathComponent(ProjectKeys.fileName)
            guard case .found(let project) = ProjectKeys.read(schema), project.keys.isEmpty == false else { return nil }
            return (path, project)
        }
    }

    /// Most recently opened first.
    func boards(kept names: Set<String>) -> [KeysBoard.Project] {
        listed.sorted { (projects[$1.path]?.seen ?? .distantPast, $0.path) < (projects[$0.path]?.seen ?? .distantPast, $1.path) }
            .map { $0.project.summary(names) }
    }

    /// The names of the projects whose list has one of `keys`.
    func using(_ keys: Set<String>) -> [String] {
        listed.filter { $0.project.keys.contains { keys.contains($0.name) } }.map { DisplayedText.field($0.project.name) }
    }

    /// The folders whose list names one of `keys`.
    func paths(using keys: Set<String>) -> [String] {
        listed.filter { $0.project.keys.contains { keys.contains($0.name) } }.map(\.path)
    }
}
