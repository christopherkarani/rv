import Foundation
import Testing
@testable import RVBoxHost
@testable import RVMicroVMCore

/// What the holder does between the box's browser and the person watching
/// it (`rv browser`), over a VM made of nothing.
@Suite("Box browser in the holder", .timeLimit(.minutes(1)))
struct BoxBrowserHolderTests {
    /// The lines the service hears, read one at a time.
    private struct Heard {
        var lines: AsyncStream<Data>.AsyncIterator

        mutating func next() async throws -> [String: Any] {
            let line = try #require(await lines.next())
            return try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        }
    }

    private func started(_ host: FakeHost) async throws -> (run: FakeRun, agent: FakeProcess, service: FakeProcess) {
        let run = try host.attach()
        var request = host.request("claude")
        request.environment += ["HTTPS_PROXY=http://rv:key@127.0.0.1:41000", "TZ=Africa/Nairobi"]
        try await run.start(request)
        try await eventually("the agent") { host.boots.first?.agent("rv-claude-1") != nil }
        let machine = try host.machine()
        return (run, try #require(machine.agent("rv-claude-1")), try #require(machine.agent("rv-box-browser")))
    }

    @Test func theServiceRunsAsRootAndHearsTheAgentsWayOut() async throws {
        let host = try FakeHost(browser: true)
        let (run, agent, service) = try await started(host)
        #expect(service.request.account == .root)
        #expect(service.request.arguments == BoxBrowser.arguments)
        #expect(service.request.environment?.contains("TZ=Africa/Nairobi") == true)
        #expect(service.request.environment?.contains { $0.contains("TOKEN") || $0.contains("PROXY") } == false)
        var heard = Heard(lines: try #require(service.request.input).makeAsyncIterator())
        let first = try await heard.next()
        #expect(first["ways"] as? [String] == ["http://rv:key@127.0.0.1:41000"])
        let way = try await heard.next()
        #expect(way["do"] as? String == "way")
        #expect(way["id"] as? String == "s1")
        agent.exits(0)
        try await run.expect(.exit(0))
        let gone = try await heard.next()
        #expect(gone["do"] as? String == "unway")
        #expect(gone["id"] as? String == "s1")
    }

    @Test func theAgentsToolsAreSentToTheBrowserOnlyWhenThereIsOne() async throws {
        let with = try FakeHost(browser: true)
        let (run, agent, _) = try await started(with)
        let environment = try #require(agent.request.environment)
        #expect(environment == BoxBrowser.applied(to: environment))
        #expect(environment.contains { $0.hasPrefix("ALL_PROXY=") })
        #expect(environment.contains("CHROME_PATH=/opt/google/chrome/chrome"))
        agent.exits(0)
        try await run.expect(.exit(0))

        let without = try FakeHost()
        let other = try without.attach()
        try await other.start(without.request("claude"))
        try await eventually("the agent") { without.boots.first?.agent("rv-claude-1") != nil }
        let plain = try #require(try without.machine().agent("rv-claude-1"))
        #expect(plain.request.environment?.contains { $0.hasPrefix("ALL_PROXY=") || $0.hasPrefix("CHROME_") } == false)
        plain.exits(0)
        try await other.expect(.exit(0))
    }

    @Test func aWatcherSeesTheScreenAndItsLinesReachTheService() async throws {
        let host = try FakeHost(browser: true)
        let (run, agent, service) = try await started(host)
        let watcher = try host.attach()
        try watcher.ask(.browser(project: host.options.project))
        try await watcher.expect(.started)
        var heard = Heard(lines: try #require(service.request.input).makeAsyncIterator())
        while try await heard.next()["do"] as? String != "hello" {}
        // A line in two pieces arrives as one.
        watcher.send(.stdin(Array(#"{"do":"#.utf8)))
        watcher.send(.stdin(Array("\"take\"}\n".utf8)))
        #expect(try await heard.next()["do"] as? String == "take")
        service.prints("{\"picture\":1}\n")
        try await eventually("the picture") { watcher.output == "{\"picture\":1}\n" }
        // Watching is no agent: the box stays up when the watcher goes.
        watcher.vanish()
        #expect(try await heard.next()["do"] as? String == "bye")
        #expect(await host.holder.sessions.count == 1)
        #expect(run.output.isEmpty)
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func aLoginTheServiceKeepsIsWrittenAndNeverShown() async throws {
        let host = try FakeHost(browser: true)
        let (run, agent, service) = try await started(host)
        let watcher = try host.attach()
        try watcher.ask(.browser(project: host.options.project))
        try await watcher.expect(.started)
        service.prints("{\"keep\":{\"site\":\"staging.example.com\",\"login\":\"{\\\"cookies\\\":[]}\"}}\n{\"picture\":2}\n")
        try await eventually("the picture after it") { watcher.output.isEmpty == false }
        #expect(watcher.output == "{\"picture\":2}\n")
        let store = BoxBrowserLoginStore(stateRoot: host.options.layout.root.path, project: host.options.id)
        #expect(store.login("staging.example.com") == Data(#"{"cookies":[]}"#.utf8))
        service.prints("{\"keep\":{\"site\":\"staging.example.com\",\"login\":null}}\n{\"picture\":3}\n")
        try await eventually("the picture after it") { watcher.output.contains("3") }
        #expect(store.sites.isEmpty)
        agent.exits(0)
        try await run.expect(.exit(0))
    }

    @Test func aBoxWithoutABrowserSaysSo() async throws {
        let host = try FakeHost()
        let early = try host.attach()
        try early.ask(.browser(project: host.options.project))
        try await eventually("a refusal") { early.refusal == "no agent runs in this box now" }
        #expect(host.boots.isEmpty)

        let run = try host.attach()
        try await run.start(host.request("claude"))
        try await eventually("the agent") { host.boots.first?.agent("rv-claude-1") != nil }
        let watcher = try host.attach()
        try watcher.ask(.browser(project: host.options.project))
        try await eventually("a refusal") { watcher.refusal == BoxBrowser.missingLine }
        let other = try host.attach()
        try other.ask(.browser(project: "/work/other"))
        try await eventually("a refusal") { other.refusal == "the request does not match this project's box" }
        try #require(try host.machine().agent("rv-claude-1")).exits(0)
        try await run.expect(.exit(0))
    }
}
