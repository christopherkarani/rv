import Foundation

#if DEBUG
/// Debug builds only: a run on a scratch home (the test suites) never reads
/// or reaches the owner's live rv: not the running rvd (it would judge and
/// log the test's commands in the owner's real log) and not the owner's
/// observe switch (it would turn every expected stop into a run).
enum OwnerHomeIsolation {
    /// A test handed in a home through `CLIProcess`, or `HOME` names another
    /// folder than this account's home directory.
    static func onScratchHome() -> Bool {
        CLIProcess.context?.home != nil || homeIsNotTheAccountHome()
    }

    static func homeIsNotTheAccountHome() -> Bool {
        guard let home = ProcessInfo.processInfo.environment["HOME"], home.isEmpty == false,
            let directory = FileManager.default.homeDirectory(forUser: NSUserName())
        else { return false }
        let account = directory.resolvingSymlinksInPath().path
        return URL(fileURLWithPath: home).resolvingSymlinksInPath().path != account
    }
}
#endif
