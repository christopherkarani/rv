import Foundation
import Testing

/// What a Linux release carries for `rv box`, and that a build which opens
/// all of it cannot become a release.
@Suite struct ReleaseLinuxBoxTests {
    private static let scripts = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Scripts")

    private func run(
        _ script: String, _ arguments: [String], environment: [String: String] = [:]
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [Self.scripts.appendingPathComponent(script).path] + arguments
        process.environment = ["PATH": "/usr/bin:/bin"].merging(environment) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-release-box-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    private func write(_ text: String, to file: URL, mode: Int) throws {
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    @Test func aLinuxReleaseCarriesWhatStartsABox() throws {
        try withFolder { folder in
            let stage = folder.appendingPathComponent("stage", isDirectory: true)
            let packs = stage.appendingPathComponent("rv_RVPacks.bundle", isDirectory: true)
            try FileManager.default.createDirectory(at: packs, withIntermediateDirectories: true)
            for name in ["rv", "rv-cli", "rvd", "rv-workspace-host", "rv-microvm", "libswiftCore.so"] {
                try write("the \(name)", to: stage.appendingPathComponent(name), mode: 0o755)
            }
            try write("the cpio", to: stage.appendingPathComponent("rv-guest-init.cpio"), mode: 0o644)
            let assets = folder.appendingPathComponent("assets", isDirectory: true)

            let made = try run("release-assets.sh", [stage.path, assets.path, "linux-aarch64"])

            #expect(made.status == 0, "\(made.output)")
            let vm = assets.appendingPathComponent("rv-microvm-linux-aarch64")
            #expect(FileManager.default.isExecutableFile(atPath: vm.path))
            let start = assets.appendingPathComponent("rv-guest-init-linux-aarch64.cpio")
            #expect(try String(contentsOf: start, encoding: .utf8) == "the cpio")
            let mode = try FileManager.default.attributesOfItem(atPath: start.path)[.posixPermissions]
            #expect((mode as? NSNumber)?.intValue == 0o644)
        }
    }

    @Test func aBuildThatOpensTheWholeBoxIsNoRelease() throws {
        try withFolder { stage in
            let file = stage.appendingPathComponent("rv-cli")
            try write("\u{0}0.3.3\u{0}", to: file, mode: 0o755)
            let clean = try run("check-no-test-owner-presence.sh", [stage.path])
            #expect(clean.status == 0, "\(clean.output)")

            try write("\u{0}0.3.3 (rv-linux-box-switch build)\u{0}", to: file, mode: 0o755)
            let opened = try run("check-no-test-owner-presence.sh", [stage.path])
            #expect(opened.status == 1)
            #expect(opened.output.contains("RV_LINUX_BOX=1"), "\(opened.output)")
        }
        // "/" is refused as a stage too, so this can never start a build.
        let release = try run("release.sh", [], environment: ["RV_LINUX_BOX": "1", "RV_RELEASE_STAGE": "/"])
        #expect(release.status == 1)
        #expect(release.output.contains("RV_LINUX_BOX is set"), "\(release.output)")
    }
}
