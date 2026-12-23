import Foundation

/// A test run never reaches the owner's real `~/.config/rv` (22 Dec 2026:
/// RVIsolation suites run under Chris's account, by hand or by the
/// self-hosted CI runner, wrote box sessions into his workspace log and rv
/// doctor reported them as his). Inside a test process whose HOME is the
/// account's own home, ``HomeDirectory/process()`` answers a scratch home
/// private to that process instead. A test that sets its own HOME keeps it.
///
/// Only a test process qualifies: `swift test` runs tests from an `.xctest`
/// bundle (an argument to `xctest` or `swiftpm-testing-helper` on macOS) or
/// a `<Target>-test-runner` program. rv itself never runs that way.
enum TestProcessHome {
    static let insideTestProcess: Bool = isTestRun(arguments: ProcessInfo.processInfo.arguments)

    /// An `.xctest` bundle anywhere in the arguments, or a program named
    /// `<Target>-test-runner` (the swift-build backend on Linux).
    static func isTestRun(arguments: [String]) -> Bool {
        let program = arguments.first.map { ($0 as NSString).lastPathComponent } ?? ""
        return program.hasSuffix("-test-runner")
            || arguments.contains { $0.hasSuffix(".xctest") || $0.contains(".xctest/") }
    }

    /// `<temp>/rv-test-home-<pid>`, owner-only, made on first use.
    static let scratch: String? = {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("rv-test-home-\(getpid())")
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        // swallow: no scratch home means HOME is used as it is, as outside tests
        guard (try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: attributes)) != nil
        else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }()

    /// The home a test process uses for `home` (its HOME): the scratch home
    /// when `home` is this account's own, else `home` unchanged.
    static func home(for home: String) -> String {
        guard insideTestProcess, home.hasPrefix("/"), isAccountHome(home), let scratch else { return home }
        return scratch
    }

    static func isAccountHome(_ home: String) -> Bool {
        guard let account = FileManager.default.homeDirectory(forUser: NSUserName()) else { return false }
        return URL(fileURLWithPath: home).resolvingSymlinksInPath().path == account.resolvingSymlinksInPath().path
    }
}
