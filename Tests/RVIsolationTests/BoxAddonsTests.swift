import Foundation
import Testing
@testable import RVIsolation

/// The Swift add-on (Chris, 2026-12-21): a folder with a top-level
/// Package.swift gets Swift read-only at /opt/rv/swift and a 4 GB box.
@Suite("Box add-ons")
struct BoxAddonsTests {
    static let agentImage = BoxAgentImage.current.reference

    static var swift: BoxAgentImage.Addon {
        get throws { try #require(BoxAgentImage.current.addon("swift")) }
    }

    @Test func theManifestCarriesSwift() throws {
        let swift = try Self.swift
        #expect(swift.marker == "Package.swift")
        #expect(swift.guestMount == "/opt/rv/swift")
        #expect(swift.memoryMiB == 4096)
        #expect(swift.source.contains("@sha256:"), "the toolchain source is pinned by digest")
        #expect(BoxAddonMount(mount: swift.guestMount, image: swift.reference) != nil)
    }

    @Test func onlyAPackageSwiftAtTheTopAsksForSwift() throws {
        #expect(BoxAddons.wanted(topLevelNames: ["Package.swift", "Sources"]).map(\.name) == ["swift"])
        #expect(BoxAddons.wanted(topLevelNames: ["package.json", "Cargo.toml"]).map(\.name) == ["browser"])
        #expect(Set(BoxAddons.wanted(topLevelNames: ["package.json", "Package.swift"]).map(\.name)) == ["browser", "swift"])
        #expect(BoxAddons.wanted(topLevelNames: ["Cargo.toml"]).isEmpty)
        #expect(BoxAddons.wanted(topLevelNames: []).isEmpty)
    }

    @Test func theFileSystemAdapterWantsARegularFileOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-addons-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file"), folder = root.appendingPathComponent("folder")
        let link = root.appendingPathComponent("link"), none = root.appendingPathComponent("none")
        for dir in [file, folder, link, none] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("// swift-tools-version: 6.4\n".utf8).write(to: file.appendingPathComponent("Package.swift"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Package.swift"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: link.appendingPathComponent("Package.swift").path, withDestinationPath: file.appendingPathComponent("Package.swift").path)
        #expect(BoxAddons.wanted(project: file.path).map(\.name) == ["swift"])
        #expect(BoxAddons.wanted(project: folder.path).isEmpty)
        #expect(BoxAddons.wanted(project: link.path).isEmpty)
        #expect(BoxAddons.wanted(project: none.path).isEmpty)
        #expect(BoxAddons.wanted(project: root.appendingPathComponent("missing").path).isEmpty)
    }

    @Test func memoryIsTheLargestNeedAndNeverLess() throws {
        let swift = try Self.swift
        #expect(BoxAddons.memoryMiB(base: nil, addons: []) == nil)
        #expect(BoxAddons.memoryMiB(base: 2048, addons: []) == 2048)
        #expect(BoxAddons.memoryMiB(base: nil, addons: [swift]) == 4096)
        #expect(BoxAddons.memoryMiB(base: 2048, addons: [swift]) == 4096)
        #expect(BoxAddons.memoryMiB(base: 8192, addons: [swift]) == 8192)
    }

    @Test func words() throws {
        let swift = try Self.swift
        #expect(BoxAddons.readyWord(swift) == "swift 6.4")
        #expect(BoxAddons.rowLabel(swift) == "Swift")
    }

    @Test func mountsParseAndRefuse() {
        let ok = BoxAddonMount(argument: "/opt/rv/swift=ghcr.io/a/b:6.4.4")
        #expect(ok?.mount == "/opt/rv/swift")
        #expect(ok?.image == "ghcr.io/a/b:6.4.4")
        #expect(ok?.name == "swift")
        #expect(ok?.argument == "/opt/rv/swift=ghcr.io/a/b:6.4.4")
        for bad in [
            "/opt/rv=ghcr.io/a", "/opt/rv/=x", "/opt/rv/Swift=x", "/opt/rv/a/b=x", "/opt/rv/../etc=x", "/usr/swift=x",
            "/opt/rv/swift=", "/opt/rv/swift=-x", "/opt/rv/swift=a b", "/opt/rv/swift=a=b", "noequals",
            "/opt/rv/-x=img", "/opt/rv/swift=\u{7f}",
        ] {
            #expect(BoxAddonMount(argument: bad) == nil, "\(bad)")
        }
    }

    @Test func aBoxSeatCarriesItsAddonsAndTheirMemory() throws {
        let swift = try Self.swift
        let profile = MicroVMProfile(workspacePath: "/Users/ada/app", options: try #require(MicroVMLaunchOptions(image: Self.agentImage)))
        let claude = try #require(IsolatedCommand(executable: "/usr/local/bin/claude", arguments: []))
        let spawn = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: profile, stateRoot: "/s", relayPorts: [],
            forwardedNames: [], nonce: "n", command: claude, addons: [swift])
        let memory = try #require(spawn.arguments.firstIndex(of: "--memory-mib"))
        #expect(spawn.arguments[memory + 1] == "4096")
        let addon = try #require(spawn.arguments.firstIndex(of: "--addon"))
        #expect(spawn.arguments[addon + 1] == "/opt/rv/swift=\(swift.reference)")
        let end = try #require(spawn.arguments.firstIndex(of: "--"))
        #expect(addon < end)
        // No add-on: the runner's own default memory, no --addon.
        let plain = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: profile, stateRoot: "/s", relayPorts: [],
            forwardedNames: [], nonce: "n", command: claude)
        #expect(plain.arguments.contains("--addon") == false)
        #expect(plain.arguments.contains("--memory-mib") == false)
        // Not a box seat (another image): add-ons never ride.
        let alpine = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: "alpine:3.20")))
        let oneShot = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: alpine, stateRoot: "/s", relayPorts: [],
            forwardedNames: [], nonce: "n", command: claude, addons: [swift])
        #expect(oneShot.arguments.contains("--addon") == false)
        #expect(oneShot.arguments.contains("--memory-mib") == false)
    }

    @Test func anOlderManifestWithoutAddonsStillDecodes() throws {
        let json = #"{"schema":1,"name":"n","version":"1","repository":"r.io/a","digest":null,"platforms":[],"base":"b","user":"u","home":"/h","agents":[],"tools":[]}"#
        let image = try JSONDecoder().decode(BoxAgentImage.self, from: Data(json.utf8))
        #expect(image.addons.isEmpty)
    }
}
