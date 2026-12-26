import Foundation
import RVMCP
import RVPresentation
import RVSecrets
import Testing
@testable import RVCLI

/// Doctor names the MCP sign-ins no keyring took.
@Suite struct DoctorTokenFilesTests {
    @Test func signInsInFilesAreNamedWithWhatWouldMoveThem() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent("rv-doctor-tokens-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: config) }
        #expect(DoctorMoreProbes.tokenFiles(configDirectory: config) { .missingTool } == nil)

        let folder = config.appendingPathComponent(MCPOAuthTokenStore.directoryName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The lock of every server, and the name of one whose tokens are in the keyring.
        for name in [".linear.lock", ".github.lock", ".github.keyring"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        #expect(DoctorMoreProbes.tokenFiles(configDirectory: config) { .missingTool } == nil)

        try Data("{}".utf8).write(to: folder.appendingPathComponent("linear.json"))
        let facts = try #require(DoctorMoreProbes.tokenFiles(configDirectory: config) { .missingTool })
        #expect(facts.servers == ["linear"])
        let check = DoctorMoreChecks.tokenFiles(facts)
        #expect(check.severity == .warn)
        #expect(check.what == "An MCP server's sign-in is in a plain file")
        #expect(check.body.first == "Any program you run can read it: linear.")
        #expect(check.body.last?.hasPrefix("Install libsecret-tools") == true)

        let locked = try #require(DoctorMoreProbes.tokenFiles(configDirectory: config) {
            .available(tool: "/usr/bin/secret-tool", environment: [:])
        })
        #expect(DoctorMoreChecks.tokenFiles(locked).body.last?.hasPrefix("Your keyring is locked") == true)
    }

    @Test func theCheckIsInDoctorsList() {
        var facts = DoctorMoreFacts()
        facts.tokenFiles = DoctorMoreFacts.TokenFiles(servers: ["a", "b"], advice: "do this")
        let paths = OwnedPaths(home: testHomeDirectory("/home/someone"))
        let checks = DoctorMoreChecks.checks(facts, paths: paths, minimumMacOS: 26)
        #expect(checks.map(\.id) == ["mcp-token-files"])
        #expect(checks.first?.body == ["Any program you run can read them: a, b.", "Do this."])
    }
}
