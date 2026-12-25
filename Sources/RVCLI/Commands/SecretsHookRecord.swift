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
    ) -> Result<String, SecretGitHookError> {
        let result = SecretGitHook.install(workTree: workTree, rvPath: rvPath)
        if case .success = result, let configDirectory, let hook = SecretGitHook.hookFile(workTree: workTree) {
            InstallRecord.add(
                InstallRecord.Entry(kind: InstallRecord.gitHookKind, target: hook.path, label: "commit check", at: Date()),
                configDirectory: configDirectory)
        }
        return result
    }
}

extension SecretsHookUninstall {
    static func uninstall(workTree: URL, configDirectory: String?) -> Result<String, SecretGitHookError> {
        let result = SecretGitHook.uninstall(workTree: workTree)
        if case .success = result, let configDirectory, let hook = SecretGitHook.hookFile(workTree: workTree) {
            InstallRecord.remove(target: hook.path, configDirectory: configDirectory)
        }
        return result
    }
}
