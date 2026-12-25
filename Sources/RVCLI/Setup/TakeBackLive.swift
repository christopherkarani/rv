import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVPresentation

extension TakeBackInputs {
    /// Reads what rv put on this Mac now. Nothing here writes.
    static func live(env: SetupEnvironment, includeBoxes: Bool = true) -> TakeBackInputs {
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        let home = layout.home.rawValue
        var inputs = TakeBackInputs()
        if includeBoxes {
            inputs.parked = env.parked().filter { $0.kind != .unknown }.map(\.folder)
        }
        let config = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        inputs.mcp = MCPHostSetup.adoptedRecords(configDirectory: config).map { record in
            Named(target: record.host + "/" + record.name,
                  label: MCPHost(rawValue: record.host)?.displayName ?? record.host)
        }
        if let snapshot = try? SetupRun.inspectInstallations(layout: layout, env: env) {
            inputs.agents = HookHost.setupSlotOrder.filter { snapshot.state(for: $0) == .wired }.map(\.displayName)
        }
        let services: [(String, String)] = [
            (SetupRun.evaluateServicePath(layout: layout, supervisor: env.supervisor), "rvd"),
            (layout.judgeLaunchAgent, "judge"),
            (layout.custodianLaunchAgent, "approvals"),
            (layout.auditForwardLaunchAgent, "audit forward"),
            (SetupRun.keeperLaunchAgent(layout), "keeper"),
            (AgentWatch.plistPath(layout: layout), "agent watch"),
        ] + SetupRun.keeperSystemdUnits(layout).map { ($0, "keeper") }
            + [AgentWatch.pathUnitPath(layout: layout), AgentWatch.serviceUnitPath(layout: layout)].map { ($0, "agent watch") }
        var seen = Set<String>()
        for (path, word) in services where files.fileExists(path) && seen.insert(path).inserted {
            inputs.services.append(Named(target: path, label: word))
        }
        let bin = layout.localBinDirectory
        let binPaths = InstallManifest.ownedBinPaths(
            binDirectory: bin,
            recordedLibraries: InstallManifest.recordedLibraries(binDirectory: bin, fileManager: env.fileManager))
        inputs.files = binPaths.filter { files.fileExists($0) || files.isSymbolicLink($0) }
        if files.fileExists(layout.approvalsApp) { inputs.files.append(layout.approvalsApp) }
        inputs.pathLines = InstallerPathLine.candidates(home: home, environment: env.shellEnvironment).filter { path in
            guard let data = files.readData(path), let text = String(data: data, encoding: .utf8) else { return false }
            return InstallerPathLine.stripped(text) != nil
        }
        inputs.recorded = InstallRecord.read(configDirectory: layout.configDirectory).entries.filter {
            files.fileExists($0.target) || $0.kind != "file"
        }
        return inputs
    }
}

/// A box that did not end, or a folder rv set aside for one: uninstall
/// brings each home before anything else goes (bold pass B5; the 20 Dec
/// review found a dead box could leave a project parked as `.rv-saved-…`).
struct UninstallParked: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// A box rv's records list (its host died, it is stuck, or its VM
        /// was left on): `rv box close`'s own close brings it home.
        case box
        /// A `.rv-saved-*` folder whose original place is free.
        case saved(original: String)
        /// A `.rv-saved-*` folder whose original place is taken: uninstall
        /// stops and removes nothing, so the person decides.
        case stuck(original: String)
        /// A `.rv-saved-*` folder from before rv recorded where folders
        /// came from: it stays where it is, named, and nothing waits on it.
        case unknown
    }

    var folder: String
    var kind: Kind

    /// Live boxes an agent works in now are asked about before this runs
    /// (`UninstallBoxes`); the rest are listed here.
    static func live(home: HomeDirectory) -> [UninstallParked] {
#if os(macOS)
        let now = Date()
        var found: [UninstallParked] = BoxRun.listings(home: home)
            .filter { BoxListRender.kind($0, now: now) != .working }
            .map { UninstallParked(folder: $0.project, kind: .box) }
        for saved in WorkspaceHosts.parkedSavedFolders(home: home.rawValue) {
            switch (saved.original, saved.originalFree, saved.guessed) {
            case (let original?, true, false):
                found.append(UninstallParked(folder: saved.path, kind: .saved(original: original)))
            case (let original?, false, false):
                found.append(UninstallParked(folder: saved.path, kind: .stuck(original: original)))
            default:
                found.append(UninstallParked(folder: saved.path, kind: .unknown))
            }
        }
        return found
#else
        // A Linux box moves no folder, so there are only the boxes.
        WorkspaceHosts.unclosedWorkspaces().map { UninstallParked(folder: $0.project, kind: .box) }
#endif
    }
}
