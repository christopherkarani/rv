import Foundation
import Testing
@testable import RVAnalytics

@Suite("PlatformSnapshot")
struct PlatformSnapshotTests {
    @Test func makeLiveUsesProcessInfoVersion() {
        let live = PlatformSnapshot.makeLive()
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #expect(
            live.osVersion
                == "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        )
        #expect(live.osBuild.isEmpty == false)
        #expect(live.osBuild.contains("/") == false)
        #expect(live.osBuild.contains(" ") == false)
    }

    @Test func explicitSnapshotRoundTrips() {
        let snapshot = PlatformSnapshot(osVersion: "1.2.3", osBuild: "build")
        #expect(snapshot.osVersion == "1.2.3")
        #expect(snapshot.osBuild == "build")
        #expect(snapshot == PlatformSnapshot(osVersion: "1.2.3", osBuild: "build"))
    }

#if !canImport(Darwin)
    @Test func linuxKernelBuildPrefersUnameThenOSRelease() {
        #expect(PlatformSnapshot.linuxKernelBuild(unameRelease: "6.12.0", osReleaseText: nil) == "6.12.0")
        #expect(PlatformSnapshot.linuxKernelBuild(unameRelease: "", osReleaseText: nil) == "unknown")
        #expect(PlatformSnapshot.linuxKernelBuild(unameRelease: nil, osReleaseText: nil) == "unknown")
        #expect(
            PlatformSnapshot.linuxKernelBuild(
                unameRelease: nil,
                osReleaseText: "BUILD_ID=abc\nVERSION_ID=24.04\n"
            ) == "abc"
        )
        #expect(
            PlatformSnapshot.linuxKernelBuild(
                unameRelease: "",
                osReleaseText: "VERSION_ID=24.04\n"
            ) == "24.04"
        )
        #expect(
            PlatformSnapshot.linuxKernelBuild(unameRelease: nil, osReleaseText: "NAME=x\n")
                == "unknown"
        )
    }

    @Test func osReleaseParsesQuotedAndBareValues() {
        let text = """
        NAME="Ubuntu"
        VERSION_ID=24.04
        BUILD_ID="abc def"
        EMPTY=
        """
        #expect(PlatformSnapshot.osReleaseValue(from: text, key: "VERSION_ID") == "24.04")
        #expect(PlatformSnapshot.osReleaseValue(from: text, key: "BUILD_ID") == "abc def")
        #expect(PlatformSnapshot.osReleaseValue(from: text, key: "NAME") == "Ubuntu")
        #expect(PlatformSnapshot.osReleaseValue(from: text, key: "EMPTY") == "")
        #expect(PlatformSnapshot.osReleaseValue(from: text, key: "MISSING") == nil)
    }
#endif
}
