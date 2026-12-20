import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVCLI

/// Doctor reads `rv observe on` from config.json, only to word a proof
/// that answered allow as an agent being watched.
struct DoctorObserveTests {
    private func withHome(config: String?, _ body: (HomeDirectory) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-doctor-observe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try #require(HomeDirectory(validating: root.path))
        if let config {
            let dir = RVPolicyPaths.configDirectory(home: home)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        try body(home)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: ManagedPolicyLocation.installedDirectory) == false))
    func observeAllInConfigIsObserving() throws {
        try withHome(config: #"{"guard":{"observe":"all"}}"#) { home in
            #expect(DoctorEnvironment.observingAll(home: home))
        }
    }

    @Test(arguments: [nil, #"{}"#, #"{"guard":{"observe":"none"}}"#, #"{"observe":"all"}"#, "not json"])
    func anythingElseIsNotObserving(config: String?) throws {
        try withHome(config: config) { home in
            #expect(DoctorEnvironment.observingAll(home: home) == false)
        }
    }
}
