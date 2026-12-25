import Foundation
import Testing
@testable import RVIsolation

/// Plan piece 1.8: one line before the first start.
@Suite("Box preflight")
struct BoxPreflightTests {
    func facts(
        host: BoxPreflightFacts.Host = .macOS(major: 26, appleSilicon: true),
        helper: Bool = true, memory: Int = 16_384, freeDisk: UInt64 = 200_000_000_000,
        tree: UInt64 = 1_200_000_000, seeded: Bool = false, download: UInt64 = 0,
        markers: [String] = []
    ) -> BoxPreflightFacts {
        BoxPreflightFacts(
            host: host, helperInstalled: helper, physicalMemoryMiB: memory, freeDiskBytes: freeDisk,
            projectTreeBytes: tree, projectSeeded: seeded, imageDownloadBytes: download,
            macOnlyMarkers: markers)
    }

    @Test func boxableProjectNamesTheWallAndWhatItNeeds() {
        let verdict = BoxPreflight.verdict(facts(download: 1_500_000_000), agent: "claude")
        #expect(verdict.wall == .linuxVM)
        #expect(verdict.memoryMiB == 2048)
        #expect(verdict.diskBytes == BoxDiskSizing.firstStartBytes(treeBytes: 1_200_000_000) + 1_500_000_000)
        #expect(verdict.line.hasPrefix("box: Linux micro-VM · "))
        #expect(verdict.line.contains("needs 2 GB memory, 2 CPUs and "))
        #expect(verdict.line.contains("first start downloads the agent image (1.5 GB)"))
        #expect(!verdict.line.contains("\n"))
    }

    @Test func aWarmProjectNeedsNoDiskAndSaysNothingAboutCopying() {
        let verdict = BoxPreflight.verdict(facts(seeded: true), agent: "codex")
        #expect(verdict.wall == .linuxVM)
        #expect(verdict.diskBytes == 0)
        #expect(verdict.line == "box: Linux micro-VM · your folder stays untouched until you keep changes · needs 2 GB memory, 2 CPUs")
    }

    @Test func firstCopyIsAnnouncedWhenTheImageIsCached() {
        let verdict = BoxPreflight.verdict(facts(), agent: "claude")
        #expect(verdict.line.hasSuffix("first start copies the project (1.2 GB)"))
    }

    @Test func projectsThatCantBeBoxedRunLeanAndSaySo() {
        let cases: [(BoxPreflightFacts, String)] = [
            (facts(host: .macOS(major: 15, appleSilicon: true)), "the micro-VM needs macOS 26 or later"),
            (facts(host: .macOS(major: 26, appleSilicon: false)), "the micro-VM needs Apple silicon"),
            (facts(host: .linux(.noKVM)), "it runs in a virtual machine of its own, and this machine has no KVM"),
            (facts(helper: false), "rv-microvm is not installed next to rv"),
            (facts(markers: ["Zed.xcworkspace", "App.xcodeproj"]), "App.xcodeproj needs macOS and the micro-VM runs Linux"),
            (facts(memory: 3072), "the box needs 2 GB of memory and this machine has 3 GB"),
            (facts(freeDisk: 1_000_000), "the box needs 2.0 GB free disk and 1.0 MB is free"),
        ]
        for (input, reason) in cases {
            let verdict = BoxPreflight.verdict(input, agent: "claude")
            #expect(verdict.wall == .lean)
            #expect(verdict.reason == reason)
            #expect(verdict.line == "box: lean defaults · \(reason) · claude runs unboxed with rv's lean stop list")
        }
    }

    @Test func linuxWithKVMBoxes() {
        #expect(BoxPreflight.verdict(facts(host: .linux(nil)), agent: "agy").wall == .linuxVM)
    }

    @Test func byteFormatting() {
        #expect(BoxPreflight.bytes(999) == "999 B")
        #expect(BoxPreflight.bytes(950_000_000) == "950 MB")
        #expect(BoxPreflight.bytes(1_234_000_000) == "1.2 GB")
        #expect(BoxPreflight.bytes(34_000_000_000) == "34 GB")
        #expect(BoxPreflight.memory(2048) == "2 GB")
        #expect(BoxPreflight.memory(1500) == "1500 MB")
    }
}
