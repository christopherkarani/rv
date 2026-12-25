#if os(macOS) || os(Linux)
import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// The folder a prepared launch starts in is the one that was prepared, or
/// the launch is refused.
@Suite("Prepared launch folder")
struct CwdIdentityTests {
    @Test func cwdIdentityClosesSwapAndRecreate() throws {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("rv-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let policy = try #require(WorkingDirectory(validating: directory.path))
        let captured = try #require(captureCwdIdentity(policyWorkspace: policy))
        // Untouched: identical.
        #expect(captureCwdIdentity(policyWorkspace: policy) == captured)
        // Rename away and recreate the same path: new inode, mismatch.
        let moved = root.appendingPathComponent("ws-moved", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: moved)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let recreated = try #require(captureCwdIdentity(policyWorkspace: policy))
        #expect(recreated != captured)
        #expect(recreated.resolvedPath == captured.resolvedPath)
        #expect(recreated.inode != captured.inode)
        // Same filesystem: device and mount source are stable across the
        // recreation, so they pin the volume rather than the directory.
        #expect(recreated.device == captured.device)
        #expect(recreated.mountSource == captured.mountSource)
        #expect(captured.mountSource.isEmpty == false)
        // Symlink repointing: resolution changes, mismatch.
        let link = root.appendingPathComponent("link", isDirectory: false)
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: directory.path)
        let linkPolicy = try #require(WorkingDirectory(validating: link.path))
        let viaLink = try #require(captureCwdIdentity(policyWorkspace: linkPolicy))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: moved.path)
        #expect(captureCwdIdentity(policyWorkspace: linkPolicy) != viaLink)
        // Missing path and regular file: no identity, fail closed.
        let missing = try #require(WorkingDirectory(
            validating: root.appendingPathComponent("nope").path))
        #expect(captureCwdIdentity(policyWorkspace: missing) == nil)
        let file = root.appendingPathComponent("file", isDirectory: false)
        try Data("x".utf8).write(to: file)
        let filePolicy = try #require(WorkingDirectory(validating: file.path))
        #expect(captureCwdIdentity(policyWorkspace: filePolicy) == nil)
    }

    @Test func liveCwdVerificationIsExact() throws {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("rv-cwdv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let policy = try #require(WorkingDirectory(validating: directory.path))
        let stamp = try #require(captureCwdIdentity(policyWorkspace: policy))
        // File systems keep a folder's creation time to a few milliseconds.
        usleep(20_000)
        // The exact helper the spawn body calls around `posix_spawn`.
        #expect(verifyLiveCwdIdentity(
            policyWorkspacePath: directory.path, expected: stamp))
        #expect(verifyLiveCwdIdentity(
            policyWorkspacePath: "", expected: stamp) == false)
        let tampered = CwdIdentityStamp(
            resolvedPath: stamp.resolvedPath, device: stamp.device,
            inode: stamp.inode, mountSource: "bogus-source", created: stamp.created)
        #expect(verifyLiveCwdIdentity(
            policyWorkspacePath: directory.path, expected: tampered) == false)
        // Recreate the path: verification fails against the old stamp.
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(verifyLiveCwdIdentity(
            policyWorkspacePath: directory.path, expected: stamp) == false)
        let fresh = try #require(captureCwdIdentity(policyWorkspace: policy))
        #expect(verifyLiveCwdIdentity(
            policyWorkspacePath: directory.path, expected: fresh))
    }
}
#endif
