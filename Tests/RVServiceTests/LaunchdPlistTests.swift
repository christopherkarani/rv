import Foundation
import Testing
@testable import RVService

@Suite(.timeLimit(.minutes(2)))
struct LaunchdPlistTests {
    /// rvd is always on: launchd starts it at load and relaunches it after
    /// any exit (a crash, or the clean exit once its binary was replaced)
    /// while the rvd binary exists, throttled so a crash loop cannot spin.
    @Test func templateIsAlwaysOn() throws {
        let url = packageRoot()
            .appendingPathComponent("Sources/RVCLI/Resources/launchd")
            .appendingPathComponent("dev.rv.evaluate.plist")
        let data = try Data(contentsOf: url)
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        let plist = try #require(object as? [String: Any])
        #expect(plist["Label"] as? String == "dev.rv.evaluate")
        let mach = try #require(plist["MachServices"] as? [String: Any])
        #expect(mach["dev.rv.evaluate"] as? Bool == true)
        let keepAlive = try #require(plist["KeepAlive"] as? [String: Any])
        #expect(keepAlive.count == 1)
        #expect(keepAlive["PathState"] as? [String: Bool] == ["@RVD_PATH@": true])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["ThrottleInterval"] as? Int == 5)
        // Hooks wait on rvd: launchd must not throttle it as a background job.
        #expect(plist["ProcessType"] as? String == "Interactive")
    }

    /// The plist's Label and Mach service, the name rvd listens on, and the
    /// label `isSupervised` trusts are one string.
    @Test func labelMatchesMachServiceAndSupervisorCheck() throws {
        let url = packageRoot()
            .appendingPathComponent("Sources/RVCLI/Resources/launchd")
            .appendingPathComponent("dev.rv.evaluate.plist")
        let object = try PropertyListSerialization.propertyList(from: try Data(contentsOf: url), format: nil)
        let plist = try #require(object as? [String: Any])
        let label = try #require(plist["Label"] as? String)
        #expect(label == RVService.machServiceName)
        let mach = try #require(plist["MachServices"] as? [String: Any])
        #expect(Array(mach.keys) == [RVService.machServiceName])
        #expect(StartupBackoff.isSupervised(environment: ["XPC_SERVICE_NAME": label]))
        #expect(StartupBackoff.isSupervised(environment: ["XPC_SERVICE_NAME": label + ".other"]) == false)
    }

    #if os(Linux)
    @Test func linuxAcceptsSocketFlag() throws {
        let flagged = try RVDLaunch.parse(arguments: ["rvd", "--socket"])
        #expect(flagged.idleExitSeconds == IdleWatchdog.defaultSeconds)
        let equals = try RVDLaunch.parse(arguments: ["rvd", "--socket=/ignored"])
        #expect(equals.idleExitSeconds == IdleWatchdog.defaultSeconds)
        #expect(equals.printVersion == false)
    }

    @Test func linuxSocketSourcesHaveNoBSDFlags() throws {
        for name in linuxOnlySocketSources {
            let url = packageRoot().appendingPathComponent("Sources/RVService/\(name)")
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text.contains("sun_len") == false, "\(name)")
            #expect(text.contains("SO_NOSIGPIPE") == false, "\(name)")
            #expect(text.contains("MSG_NOSIGNAL"), "\(name)")
            #expect(text.contains("AF_UNIX"), "\(name)")
        }
    }
    #else
    @Test func productionRejectsSocketFlag() {
        #expect(throws: RVDLaunchError.socketUnsupported) {
            try RVDLaunch.parse(arguments: ["rvd", "--socket", "/tmp/rv.sock"])
        }
        #expect(throws: RVDLaunchError.socketUnsupported) {
            try RVDLaunch.parse(arguments: ["rvd", "--socket=/tmp/rv.sock"])
        }
    }

    /// macOS production surface: the XPC Mach service (hook path) plus exactly
    /// one AF_UNIX socket (SDK path) via `UnixSocketListener`. Nothing else
    /// may open sockets, and TCP listeners stay banned.
    @Test func productionSocketSurfaceIsExplicit() throws {
        let root = packageRoot().appendingPathComponent("Sources")
        let files = try swiftFiles(under: root.appendingPathComponent("RVService"))
            + swiftFiles(under: root.appendingPathComponent("rvd"))
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            if linuxOnlySocketSources.contains(url.lastPathComponent) {
                // Not macOS surface only while the whole file is Linux-gated;
                // the Linux run checks it in linuxSocketSourcesHaveNoBSDFlags.
                let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.isEmpty == false }
                #expect(lines.first == "#if os(Linux)", "\(url.lastPathComponent)")
                #expect(lines.last == "#endif", "\(url.lastPathComponent)")
                continue
            }
            let mayListen = url.lastPathComponent == "UnixSocketListener.swift"
            #expect(text.contains("AF_UNIX") == false || mayListen)
            #expect(text.contains("NWListener") == false)
            let mayMentionSocket = url.lastPathComponent == "RVDLaunch.swift"
                || url.lastPathComponent == "main.swift"
                || url.lastPathComponent == "RVDProcess.swift"
            #expect(text.contains("--socket") == false || mayMentionSocket)
        }
        let _: XPCEvaluateListener.Type = XPCEvaluateListener.self
        let _: UnixSocketListener.Type = UnixSocketListener.self
    }
    #endif
}

/// rvd's socket server framing and the Swift CLI's client connection: both
/// compile on Linux only.
private let linuxOnlySocketSources = ["UnixFrameTransport.swift", "UnixServiceConnection.swift"]

private func packageRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func swiftFiles(under root: URL) throws -> [URL] {
    guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
        return []
    }
    return enumerator.compactMap { item in
        guard let url = item as? URL, url.pathExtension == "swift" else { return nil }
        return url
    }
}
