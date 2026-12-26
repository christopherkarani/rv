import Foundation
import RVIsolation

extension InstallRecord {
    /// This process's rv config dir, nil without a home.
    static var home: String? { CLIProcess.home().map { OwnedPaths(home: $0).configDirectory } }
}

extension SecretsHookInstall {
    /// Installs the block and records the file, so `rv uninstall` can take
    /// it back out.
    static func install(
        workTree: URL, rvPath: String, configDirectory: String?
    ) throws(SecretGitHookError) -> String {
        let said = try SecretGitHook.install(workTree: workTree, rvPath: rvPath)
        if let configDirectory, let hook = SecretGitHook.hookFile(workTree: workTree) {
            InstallRecord.add(
                InstallRecord.Entry(kind: InstallRecord.gitHookKind, target: hook.path, label: "commit check", at: Date()),
                configDirectory: configDirectory)
        }
        return said
    }
}

extension SecretsHookUninstall {
    static func uninstall(workTree: URL, configDirectory: String?) throws(SecretGitHookError) -> String {
        let said = try SecretGitHook.uninstall(workTree: workTree)
        if let configDirectory, let hook = SecretGitHook.hookFile(workTree: workTree) {
            InstallRecord.remove(target: hook.path, configDirectory: configDirectory)
        }
        return said
    }
}
