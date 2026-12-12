#if os(macOS)
import Darwin
import Foundation
import Security
import RVDomain
import Testing
@testable import RVIsolation

/// Only "the code on disk does not match what is running" reads as a
/// stale host; anything else keeps the usual refusal.
@Test func onlyStaticCodeChangedIsAStaleBuild() {
    #expect(WorkspaceHostStaleBuild.isStaleBuild(errSecCSStaticCodeChanged))
    #expect(WorkspaceHostStaleBuild.isStaleBuild(-67034))
    for status: OSStatus in [errSecSuccess, errSecCSUnsigned, errSecCSSignatureFailed, errSecCSReqFailed,
                             errSecCSNoSuchCode, errSecCSGuestInvalid] {
        #expect(WorkspaceHostStaleBuild.isStaleBuild(status) == false)
    }
}

private func endpoint(hostPID: Int32?) -> WorkspaceEndpoint {
    WorkspaceEndpoint(
        host: WorkspaceHostID(rawValue: UUID()), workspace: UUID(), canonicalPath: "/p", socketPath: "/p.sock",
        socketDevice: 1, socketInode: 2, ownerToken: UUID(), uid: getuid(), hostPID: hostPID)
}

/// No pid (an older host), launchd, a pid that is gone, and a live process
/// that is not rv-workspace-host (this test runner) are never stale.
@Test func noPidOrAnotherProgramIsNeverStale() {
    #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(hostPID: nil)) == nil)
    #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(hostPID: 1)) == nil)
    #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(hostPID: 0)) == nil)
    #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(hostPID: Int32.max)) == nil)
    #expect(WorkspaceHostStaleBuild.stalePID(of: endpoint(hostPID: getpid())) == nil)
}

/// The live case: an rv-workspace-host keeps running after an update
/// renames a new build over its file. Running, it is fine; replaced, its
/// pid is named.
@Test func aHostWhoseFileWasReplacedIsStale() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-stale-host-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = directory.appendingPathComponent(WorkspaceHostStaleBuild.hostExecutableName)
    // Ad-hoc copies, as a dev build is: a copied platform binary is not
    // looked up by pid once its file is gone.
    func signedCopy(of source: String, to target: URL) throws {
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: target)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", target.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        #expect(sign.terminationStatus == 0)
    }
    try signedCopy(of: "/bin/sleep", to: host)
    let process = Process()
    process.executableURL = host
    process.arguments = ["30"]
    try process.run()
    defer { process.terminate(); process.waitUntilExit() }
    let running = endpoint(hostPID: process.processIdentifier)
    #expect(WorkspaceHostStaleBuild.stalePID(of: running) == nil)

    let update = directory.appendingPathComponent("update")
    try signedCopy(of: "/bin/cat", to: update)
    #expect(rename(update.path, host.path) == 0)
    #expect(WorkspaceHostStaleBuild.stalePID(of: running) == process.processIdentifier)
}
#endif
