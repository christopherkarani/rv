import Foundation
import Testing
@testable import RVIsolation

@Test func agentBinResolveWithMissingBinDirGrantsNothing() {
    let resolution = AgentBin.resolve(
        binDirectory: "/nonexistent-rv-agent-bin", home: "/nonexistent-rv-home"
    )
    #expect(resolution.directory == "/nonexistent-rv-agent-bin")
    #expect(resolution.executables.isEmpty)
    #expect(resolution.trees.isEmpty)
    #expect(resolution.credentials.isEmpty)
    #expect(resolution.writableTrees.isEmpty)
}
