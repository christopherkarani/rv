import Foundation
import Testing
@testable import RVMCP

/// rvd's look at apps that ask rv for a server it no longer has.
@Suite("MCP setup watch")
struct MCPSetupWatchTests {
    final class Mac {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-setup-watch-\(UUID().uuidString)", isDirectory: true)
        var config: URL { home.appendingPathComponent(".config/rv", isDirectory: true) }

        init() throws {
            try FileManager.default.createDirectory(
                at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        func cursor(_ servers: [String]) throws {
            let entries = servers.map { #""\#($0)": {"command": "/bin/sh", "args": ["mcp", "serve", "--server", "\#($0)"]}"# }
            let folder = home.appendingPathComponent(".cursor", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{\"mcpServers\": {\(entries.joined(separator: ", "))}}".utf8).write(to: folder.appendingPathComponent("mcp.json"))
        }

        /// The gateway is `/bin/sh` here: rv knows its own entries by file.
        func watch() -> MCPSetupWatch {
            MCPSetupWatch(home: home, configDirectory: config, environment: [:], rvExecutable: "/bin/sh")
        }
    }

    @Test func aMissingSetupIsToldOnceEvenAfterRvdRestarts() throws {
        let mac = try Mac()
        try mac.cursor(["wax"])
        var watch = mac.watch()
        // The first look only suspects: a server may be on its way in.
        #expect(watch.look() == nil)
        #expect(watch.look() == "Cursor can't start wax: its setup is missing. Run rv mcp fix")
        #expect(watch.look() == nil)
        var restarted = mac.watch()
        #expect(restarted.look() == nil)
        #expect(restarted.look() == nil)
    }

    @Test func severalAreOneNotificationAndAReturnedOneCanBeToldAgain() throws {
        let mac = try Mac()
        try mac.cursor(["wax", "memory"])
        var watch = mac.watch()
        _ = watch.look()
        #expect(watch.look() == "2 MCP servers can't start: their setups are missing. Run rv mcp fix")
        try mac.cursor([])
        #expect(watch.look() == nil)
        #expect(MCPHealthFile(configDirectory: mac.config).load().isEmpty)
        try mac.cursor(["wax"])
        #expect(watch.look() == nil)
        #expect(watch.look() == "Cursor can't start wax: its setup is missing. Run rv mcp fix")
    }

    @Test func otherAppsAndAMidwayAddAreNotNews() throws {
        let mac = try Mac()
        try mac.cursor(["wax"])
        var watch = mac.watch()
        #expect(watch.look() == nil)
        try mac.cursor([])
        #expect(watch.look() == nil)
        // What is known of a server that works stays.
        let health = MCPHealthFile(configDirectory: mac.config)
        #expect(health.note(["linear": .up]))
        #expect(watch.look() == nil)
        #expect(health.load() == ["linear": .up])
    }
}
