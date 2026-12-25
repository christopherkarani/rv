import Foundation
import Testing
@testable import RVIsolationCore

struct DesktopNoticeTests {
    private static let bus = ["DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus", "XDG_RUNTIME_DIR": "/run/user/1000"]

    @Test func onAMacTheTextIsAnArgumentOfTheScript() {
        let launch = DesktopNotice.onMac("rv stopped \"x\" & then")
        #expect(launch.program == "/usr/bin/osascript")
        #expect(launch.arguments.last == "rv stopped \"x\" & then")
        #expect(launch.arguments.dropLast().contains { $0.contains("stopped") } == false)
    }

    /// A notice's body is markup, and notify-send reads `\n` in it as a line
    /// break: a command that has either is shown as it was typed.
    @Test func onLinuxTheTextIsShownAsItIs() throws {
        let launch = try #require(DesktopNotice.onLinux(#"rv stopped <b>a</b> & c\n"#, bus: Self.bus, isExecutable: { _ in true }))
        #expect(launch.program == "/usr/bin/notify-send")
        #expect(launch.arguments == ["--app-name=rv", "--", "rv", #"rv stopped &lt;b&gt;a&lt;/b&gt; &amp; c\\n"#])
        #expect(launch.environment == Self.bus.merging(["PATH": "/usr/bin:/bin", "LC_ALL": "C.UTF-8"]) { $1 })
    }

    @Test(arguments: ["--version", "-u critical"])
    func aTextIsNeverAnOption(_ text: String) throws {
        let launch = try #require(DesktopNotice.onLinux(text, bus: Self.bus, isExecutable: { _ in true }))
        #expect(launch.arguments.firstIndex(of: "--") == 1)
        #expect(launch.arguments.last == text)
    }

    @Test func aNoticeIsOneLineWithoutControlCharacters() throws {
        let text = "a\nb\u{1B}[31mc\u{202E}d\u{2028}e"
        #expect(DesktopNotice.onMac(text).arguments.last == "a b [31mc d e")
        #expect(DesktopNotice.onLinux(text, bus: Self.bus, isExecutable: { _ in true })?.arguments.last == "a b [31mc d e")
        #expect(DesktopNotice.onMac(String(repeating: "x", count: 5_000)).arguments.last?.count == 400)
    }

    @Test func onLinuxNothingRunsWithoutTheToolOrADesktopSession() {
        #expect(DesktopNotice.onLinux("a", bus: nil, isExecutable: { _ in true }) == nil)
        #expect(DesktopNotice.onLinux("a", bus: Self.bus, isExecutable: { _ in false }) == nil)
    }

    @Test func aRunIsHeldUntilItExits() async throws {
        let done = Process()
        done.executableURL = URL(fileURLWithPath: "/bin/sh")
        done.arguments = ["-c", "exit 0"]
        DesktopNotice.run(done)
        for _ in 0..<200 where DesktopNotice.runningCount > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(DesktopNotice.runningCount == 0)
    }
}

struct SessionBusTests {
    /// The uid's own socket comes first: a value in the environment may have
    /// been set by whatever started this program.
    @Test func theOwnSocketComesBeforeTheEnvironment() {
        let said = ["DBUS_SESSION_BUS_ADDRESS": " unix:path=/tmp/other \n", "XDG_RUNTIME_DIR": "/tmp"]
        #expect(SessionBus.variables(in: said, uid: 7, isOwnedSocket: { $0 == "/run/user/7/bus" && $1 == 7 })
            == ["DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/7/bus", "XDG_RUNTIME_DIR": "/run/user/7"])
        #expect(SessionBus.variables(in: said, uid: 7, isOwnedSocket: { _, _ in false })
            == ["DBUS_SESSION_BUS_ADDRESS": "unix:path=/tmp/other", "XDG_RUNTIME_DIR": "/tmp"])
    }

    @Test(arguments: [[:], ["DBUS_SESSION_BUS_ADDRESS": " "], ["DBUS_SESSION_BUS_ADDRESS": "a\nb"]])
    func thereIsNoneToMakeUp(_ environment: [String: String]) {
        #expect(SessionBus.variables(in: environment, uid: 7, isOwnedSocket: { _, _ in false }) == nil)
    }
}
