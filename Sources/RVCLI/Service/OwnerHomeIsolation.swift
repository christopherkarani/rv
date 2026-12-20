import Foundation

#if DEBUG
/// Debug builds only: a run on a scratch home (the test suites) never reads
/// or reaches the owner's live rv: not the running rvd (it would judge and
/// log the test's commands in the owner's real log) and not the owner's
/// observe switch (it would turn every expected stop into a run).
enum OwnerHomeIsolation {
    /// The test process itself (its own HOME is the owner's), a test handed
    /// in a home through `CLIProcess`, or `HOME` names another folder than
    /// this account's home directory (a built rv a test spawned).
    static func onScratchHome() -> Bool {
        insideTestProcess || CLIProcess.context?.home != nil || homeIsNotTheAccountHome()
    }

    /// `swift test` runs the tests from a `.xctest` bundle: as the program
    /// on Linux, as an argument to `xctest` / `swiftpm-testing-helper` on macOS.
    static let insideTestProcess: Bool = ProcessInfo.processInfo.arguments.contains {
        $0.hasSuffix(".xctest") || $0.contains(".xctest/")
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
