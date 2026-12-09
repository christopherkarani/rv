import Foundation
import Testing
@testable import RVIsolation

/// Box-first 7.7: Mac-only projects take the cage.
@Suite("MacOnlyProject")
struct MacOnlyProjectTests {
    @Test func anXcodeProjectIsMacOnly() {
        let evidence = MacOnlyProject.evidence(names: ["README.md", "App.xcodeproj", "App"], packageManifest: nil)
        #expect(evidence == .xcodeProject("App.xcodeproj"))
        #expect(evidence?.reason == "this is an Xcode project (App.xcodeproj)")
    }

    @Test func aWorkspaceWinsOverTheProjectInsideIt() {
        let evidence = MacOnlyProject.evidence(
            names: ["App.xcodeproj", "App.xcworkspace", "App.xcodeproj/project.xcworkspace"], packageManifest: nil)
        #expect(evidence == .xcodeProject("App.xcworkspace"))
    }

    /// A Flutter or React Native app keeps its Xcode project one level down.
    @Test func aNestedIOSFolderCounts() {
        let evidence = MacOnlyProject.evidence(
            names: ["ios", "android", "ios/Runner.xcworkspace", "pubspec.yaml"], packageManifest: nil)
        #expect(evidence == .xcodeProject("ios/Runner.xcworkspace"))
    }

    @Test func swiftPMsOwnHiddenFolderIsNotAPlayground() {
        // Xcode and SwiftPM keep `.swiftpm/` in every package (rv's own
        // repo has one): a Linux-buildable package must stay in the VM.
        let names = [".swiftpm", ".swiftpm/xcode", "Package.swift", "Sources", "tools/.playground"]
        #expect(MacOnlyProject.evidence(names: names, packageManifest: "platforms: [.macOS(.v14)]") == nil)
        #expect(MacOnlyProject.evidence(names: ["demo/Sketch.swiftpm"], packageManifest: nil) == .playground("demo/Sketch.swiftpm"))
    }

    @Test func playgroundsPodsAndGeneratorsCount() {
        #expect(MacOnlyProject.evidence(names: ["Sketch.swiftpm"], packageManifest: nil) == .playground("Sketch.swiftpm"))
        #expect(MacOnlyProject.evidence(names: ["Podfile", "src"], packageManifest: nil) == .appleDependencies("Podfile"))
        #expect(MacOnlyProject.evidence(names: ["Cartfile"], packageManifest: nil) == .appleDependencies("Cartfile"))
        #expect(MacOnlyProject.evidence(names: ["project.yml"], packageManifest: nil)
            == .generatedXcodeProject("project.yml"))
        #expect(MacOnlyProject.evidence(names: ["Tuist", "Project.swift"], packageManifest: nil)
            == .generatedXcodeProject("Project.swift"))
    }

    @Test func aPackageForIOSIsMacOnly() {
        let manifest = """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(
                name: "Widgets",
                platforms: [.iOS(.v17), .macOS(.v14)],
                targets: [.target(name: "Widgets")]
            )
            """
        let evidence = MacOnlyProject.evidence(names: ["Package.swift", "Sources"], packageManifest: manifest)
        #expect(evidence == .applePackage("targets iOS"))
        #expect(evidence?.reason == "Package.swift targets iOS")
    }

    /// A minimum macOS version is how cross-platform packages name the
    /// Macs they support; rv's own manifest is one, and it builds on Linux.
    @Test func aMacOSMinimumAloneIsNotMacOnly() {
        let manifest = """
            let package = Package(name: "Tool", platforms: [.macOS(.v13)], targets: [])
            """
        #expect(MacOnlyProject.evidence(names: ["Package.swift"], packageManifest: manifest) == nil)
    }

    @Test func aPackageThatNamesLinuxIsNotMacOnly() {
        let manifest = """
            let package = Package(
                name: "Net", platforms: [.iOS(.v15), .macOS(.v12)],
                targets: [.target(name: "Net", dependencies: [.product(name: "NIO", package: "nio",
                    condition: .when(platforms: [.linux]))])]
            )
            """
        #expect(MacOnlyProject.evidence(names: ["Package.swift"], packageManifest: manifest) == nil)
    }

    @Test func aLinkedFrameworkIsMacOnly() {
        let manifest = """
            let package = Package(name: "Cam", targets: [
                .target(name: "Cam", linkerSettings: [.linkedFramework("AVFoundation")])])
            """
        #expect(MacOnlyProject.evidence(names: ["Package.swift"], packageManifest: manifest)
            == .applePackage("links an Apple framework"))
    }

    @Test func commentedOutPlatformsDoNotCount() {
        let manifest = """
            let package = Package(name: "Tool", // platforms: [.iOS(.v17)]
                targets: [])
            """
        #expect(MacOnlyProject.evidence(names: ["Package.swift"], packageManifest: manifest) == nil)
    }

    @Test func aPlainProjectIsNot() {
        #expect(MacOnlyProject.evidence(names: ["package.json", "src", "src/index.ts"], packageManifest: nil) == nil)
    }

    /// The adapter on a real folder: vendored and build folders are not
    /// looked into, a nested iOS folder is.
    @Test func scanReadsOneLevelDownAndSkipsBuildFolders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-maconly-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        try manager.createDirectory(
            at: root.appendingPathComponent("node_modules/dep/Dep.xcodeproj"), withIntermediateDirectories: true)
        #expect(MacOnlyProject.scan(project: root) == nil)
        try manager.createDirectory(
            at: root.appendingPathComponent("ios/Runner.xcworkspace"), withIntermediateDirectories: true)
        #expect(MacOnlyProject.scan(project: root) == .xcodeProject("ios/Runner.xcworkspace"))
    }

    @Test func scanReadsPackageSwift() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-maconly-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("let package = Package(name: \"W\", platforms: [.watchOS(.v10)])\n".utf8)
            .write(to: root.appendingPathComponent("Package.swift"))
        #expect(MacOnlyProject.scan(project: root) == .applePackage("targets watchOS"))
    }
}
