import Foundation
import RVDomain
import RVPresentation
import RVService
import RVTheme

/// `rv hooks fix`: puts rv's hook back in every agent that lost it or holds
/// an old one, then proves it. Another tool's file is replaced only on the
/// owner's yes at a terminal, and is kept beside it.
enum HooksFix {
    enum End: Equatable {
        case fixed(HookProofOutcome)
        case failed(String)
    }

    /// Where a replaced file is kept: `hooks.json.before-rv`, then `-2`.
    static func keptPath(_ path: String, exists: (String) -> Bool) -> String {
        let first = path + ".before-rv"
        guard exists(first) else { return first }
        return (2...).lazy.map { "\(first)-\($0)" }.first { exists($0) == false } ?? first
    }

    /// Writes `host`'s hook as `rv setup` would and proves it. `replacing`
    /// first moves another tool's file aside, and puts it back if rv's
    /// hook can't be written.
    static func repair(_ host: HookHost, env: SetupEnvironment, replacing: Bool = false) async -> End {
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        do {
            try SetupRun.requireInstalledCopy(env)
            try SetupRun.requireTrustedDaemon(env)
        } catch {
            return .failed("rv needs a look first: \(CommandVocabulary.Command.doctor.invocation)")
        }
        if let interpreter = AdapterRuntime.interpreter(for: host), env.resolveInterpreter(interpreter) == nil {
            return .failed("\(interpreter) doesn't run on this machine")
        }
        var moved: (from: String, to: String)?
        func undoMove() {
            guard let moved, files.fileExists(moved.from) == false else { return }
            try? env.fileManager.moveItem(atPath: moved.to, toPath: moved.from)
        }
        do {
            var snapshot = try inspect(env, layout: layout, files: files)
            if replacing, HostAdapterInstallation.wholeProgramHosts.contains(host), snapshot.state(for: host) == .occupied,
               let path = layout.hostAdapters.first(where: { $0.host == host })?.destination {
                let kept = keptPath(path) { files.fileExists($0) || files.isSymbolicLink($0) }
                try env.fileManager.moveItem(atPath: path, toPath: kept)
                moved = (path, kept)
                snapshot = try inspect(env, layout: layout, files: files)
            }
            guard case .write(let write) = SetupWorkPlanBuilder.step(
                for: host, installation: snapshot.installation(for: host), layout: layout, force: false),
                case .wired = try HostLifecycle.perform(write, env: env, layout: layout, files: files)
            else {
                undoMove()
                return .failed("rv couldn't write its hook")
            }
            let after = try SetupRun.inspectInstallations(layout: layout, env: env)
            let proofs = await DoctorHookEntrypoints.prove(after, paths: layout, fileManager: env.fileManager)
                .filter { $0.host == host }
            HookProofTimes(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)).record(proofs)
            return .fixed(proofs.first?.outcome ?? .couldNotRun)
        } catch {
            undoMove()
            return .failed("rv couldn't write its hook")
        }
    }

    /// Setup's view, with an agent rv wired before counted as here.
    private static func inspect(
        _ env: SetupEnvironment, layout: OwnedPaths, files: FileOps
    ) throws -> HostAdapterInstallationSnapshot {
        try SetupRun.inspectInstallations(layout: layout, env: env).rewiring(
            remembered: WiredAgentsRecord(
                configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)).read(),
            exists: { files.fileExists($0) || files.isSymbolicLink($0) })
    }
}
