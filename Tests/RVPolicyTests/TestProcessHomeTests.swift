import Foundation
import Testing
@testable import RVPolicy

/// 22 Dec 2026: suites run under the owner's account wrote box sessions into
/// the owner's real rv log. A test process never answers the account's own
/// home; a home a test chose stays its own.
@Suite("Test processes keep off the owner's rv state")
struct TestProcessHomeTests {
    @Test func theAccountHomeReadsAsAScratchHomeHere() throws {
        #expect(TestProcessHome.insideTestProcess)
        let account = try #require(FileManager.default.homeDirectory(forUser: NSUserName())).path
        let scratch = TestProcessHome.home(for: account)
        #expect(scratch != account)
        #expect(scratch.contains("rv-test-home-\(getpid())"))
        #expect(FileManager.default.fileExists(atPath: scratch))
    }

    @Test func onlyATestRunCounts() {
        #expect(TestProcessHome.isTestRun(arguments: ["/x/RVPolicyTests-test-runner"]))
        #expect(TestProcessHome.isTestRun(arguments: ["xctest", "/x/rvPackageTests.xctest"]))
        #expect(TestProcessHome.isTestRun(arguments: ["/usr/local/bin/rv", "status"]) == false)
        #expect(TestProcessHome.isTestRun(arguments: []) == false)
    }

    @Test func aHomeTheTestChoseIsKept() {
        #expect(TestProcessHome.home(for: "/tmp/rv-some-test-home") == "/tmp/rv-some-test-home")
        #expect(TestProcessHome.home(for: "") == "")
    }

    @Test func theProcessConfigDirectoryIsNeverTheAccounts() throws {
        guard let config = HomeDirectory.processConfigDirectory() else { return }
        let account = try #require(FileManager.default.homeDirectory(forUser: NSUserName()))
        if ProcessInfo.processInfo.environment["HOME"].map(TestProcessHome.isAccountHome) == true {
            #expect(config.path.hasPrefix(account.resolvingSymlinksInPath().path + "/.config") == false)
        }
    }

    /// 22 Dec 2026: cages built in RVIsolation suites took HOME straight
    /// from the environment and left 274 `~/.config/rv/workspaces` folders
    /// in Chris's account per full run.
    @Test func theProcessEnvironmentCarriesTheSameHome() throws {
        let environment = HomeDirectory.processEnvironment()
        let raw = ProcessInfo.processInfo.environment["HOME"]
        #expect(environment["HOME"] == raw.map(TestProcessHome.home(for:)))
        if let raw, TestProcessHome.isAccountHome(raw) {
            #expect(environment["HOME"] != raw)
            #expect(environment["HOME"] == HomeDirectory.processValidatedHome())
        }
        #expect(environment["PATH"] == ProcessInfo.processInfo.environment["PATH"])
    }
}
