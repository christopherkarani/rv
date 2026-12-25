import Foundation
import RVIsolation
import Synchronization
import Testing
@testable import RVCLI

/// A box port the person said yes to, in their browser (Linux).
@Suite("Box page")
struct BoxPageTests {
    @Test(arguments: [["DISPLAY": ":0"], ["WAYLAND_DISPLAY": "wayland-0"], ["DISPLAY": "", "WAYLAND_DISPLAY": "wayland-0"]])
    func aDesktopShowsThePage(environment: [String: String]) {
        #expect(BoxPage.page(port: 3000, environment: environment)?.absoluteString == "http://localhost:3000")
    }

    /// `xdg-open` would start a text browser over the agent.
    @Test(arguments: [[:], ["DISPLAY": ""], ["SSH_TTY": "/dev/pts/1"]])
    func aTerminalAloneOpensNothing(environment: [String: String]) {
        #expect(BoxPage.page(port: 3000, environment: environment) == nil)
        BoxPage.open(port: 3000, environment: environment) { Issue.record("opened \($0)") }
    }

    /// Some openers stay as long as the browser: the agent's screen goes on.
    @Test func anOpenerThatStaysHoldsNothingUp() async throws {
        let opened = Mutex<URL?>(nil)
        let release = DispatchSemaphore(value: 0)
        BoxPage.open(port: 5173, environment: ["DISPLAY": ":0"]) { page in
            opened.withLock { $0 = page }
            release.wait()
        }
        for _ in 0..<500 where opened.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(opened.withLock { $0?.absoluteString } == "http://localhost:5173")
        release.signal()
    }

    @Test func onlyAPersonAtATerminalIsAsked() throws {
        let launch = try #require(MicroVMLaunchOptions(image: "alpine"))
        #expect(BoxPage.asks(launch, atTerminal: false) == false)
        #expect(BoxPage.asks(nil, atTerminal: true) == false)
        #if os(macOS)
        #expect(BoxPage.asks(launch, atTerminal: true) == false)
        #endif
    }
}
