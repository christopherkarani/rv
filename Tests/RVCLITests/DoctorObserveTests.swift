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
            let file = dir.appendingPathComponent("config.json")
            try Data(config.utf8).write(to: file)
            // Owner-only, as rv writes it: a group- or other-writable
            // config.json never turns observe on (ObserveAllSwitch), and a
            // umask of 0 would otherwise make it 0666.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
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
