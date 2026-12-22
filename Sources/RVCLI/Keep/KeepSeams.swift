import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVIsolation

/// The one live call that checks a key. Production sends the probe with
/// `DirectHTTP` (no redirect is followed, so the key reaches only the
/// probe's host); tests answer with a fixed status and never touch the network.
struct KeyChecker: Sendable {
    var check: @Sendable (KeyProbe, FoundKeyValue) -> KeyCheck

    static let timeout: TimeInterval = 8

    static let live = KeyChecker { probe, value in
        #if RV_TEST_OWNER_PRESENCE
        if let standIns = TestStandIns.current { return standIns.answer }
        #endif
        guard let url = probe.url else { return .offline }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        for (name, text) in probe.headers(for: value) { request.setValue(text, forHTTPHeaderField: name) }
        switch DirectHTTP.send(request) {
        case .status(let code): return probe.rejects.contains(code) ? .rejected(code) : KeyCheck.classify(status: code)
        case .failed: return .offline
        }
    }

    /// Answers every probe with `outcome`.
    static func fixed(_ outcome: KeyCheck) -> KeyChecker { KeyChecker { _, _ in outcome } }
}

/// What a clipboard read found. The value never prints (`FoundKeyValue`).
enum ClipboardReading: Sendable, Equatable {
    case value(FoundKeyValue)
    case empty
    /// No clipboard rv can read here, and why, in a few words.
    case unavailable(String)
}

/// The system clipboard, behind a seam: macOS `NSPasteboard`
/// (`KeepClipboardMac.swift`), Linux `wl-paste` / `xclip` when installed,
/// and a fake in tests. `wipe` empties the clipboard only while it still
/// holds `value`: something copied since is never thrown away.
struct KeepClipboard: Sendable {
    var read: @Sendable () -> ClipboardReading
    /// True when the clipboard held `value` and is now empty.
    var wipe: @Sendable (_ value: FoundKeyValue) -> Bool
    /// Changes when something is copied; the text itself is not read.
    var stamp: @Sendable () -> Int = { 0 }
    /// Puts `value` there, for the owner alone. False when it could not.
    var write: @Sendable (_ value: FoundKeyValue) -> Bool = { _ in false }

    static func current(environment: [String: String]) -> KeepClipboard {
        #if canImport(AppKit)
        #if RV_TEST_OWNER_PRESENCE
        if let standIns = TestStandIns(environment) { return .pasteboard(named: standIns.name) }
        #endif
        return .pasteboard()
        #else
        return LinuxClipboard.make(environment: environment)
        #endif
    }
}

/// Which Linux clipboard tool rv uses, picked from the session type and
/// what is installed. Pure.
enum LinuxClipboardTool: Sendable, Equatable {
    /// wl-clipboard: `wl-paste` reads, `wl-copy --clear` wipes.
    case wayland(paste: String, copy: String)
    /// `xclip -selection clipboard`.
    case x11(xclip: String)

    static func pick(environment: [String: String], find: (String) -> String?) -> LinuxClipboardTool? {
        if (environment["WAYLAND_DISPLAY"] ?? "").isEmpty == false, let paste = find("wl-paste"),
            let copy = find("wl-copy")
        {
            return .wayland(paste: paste, copy: copy)
        }
        if (environment["DISPLAY"] ?? "").isEmpty == false, let xclip = find("xclip") { return .x11(xclip: xclip) }
        return nil
    }

    var readArguments: (String, [String]) {
        switch self {
        case .wayland(let paste, _): (paste, ["--no-newline"])
        case .x11(let xclip): (xclip, ["-selection", "clipboard", "-o"])
        }
    }

    var writeArguments: (String, [String]) {
        switch self {
        case .wayland(_, let copy): (copy, [])
        case .x11(let xclip): (xclip, ["-selection", "clipboard", "-i"])
        }
    }

    var clearArguments: (String, [String]) {
        switch self {
        case .wayland(_, let copy): (copy, ["--clear"])
        case .x11(let xclip): (xclip, ["-selection", "clipboard", "-i", "/dev/null"])
        }
    }
}

enum LinuxClipboard {
    static let unavailable = "no clipboard tool here (wl-clipboard or xclip)"

    static func make(environment: [String: String]) -> KeepClipboard {
        guard let tool = LinuxClipboardTool.pick(environment: environment, find: find) else {
            return KeepClipboard(read: { .unavailable(unavailable) }, wipe: { _ in false })
        }
        let child = childEnvironment(environment)
        @Sendable func readNow() -> Data? {
            let (program, arguments) = tool.readArguments
            guard let run = BoundedProcess.run(
                program, arguments, environment: child, timeout: 5, maximumOutputBytes: 64 * 1024),
                run.status == 0
            else { return nil }
            return Data(run.stdout)
        }
        return KeepClipboard(
            read: {
                guard var data = readNow() else { return .empty }
                while let last = data.last, last == 10 || last == 13 { data.removeLast() }
                return data.isEmpty ? .empty : .value(FoundKeyValue(bytes: data))
            },
            wipe: { value in
                guard var data = readNow() else { return false }
                while let last = data.last, last == 10 || last == 13 { data.removeLast() }
                guard data == value.bytes else { return false }
                // Known race: something copied between this read and the clear
                // below is cleared too. wl-clipboard and xclip have no
                // compare-and-clear (macOS uses changeCount), so it stays a
                // window of one process launch.
                let (program, arguments) = tool.clearArguments
                return BoundedProcess.run(program, arguments, environment: child, timeout: 5)?.status == 0
            },
            // No change count here, so the text says it changed.
            stamp: { readNow()?.hashValue ?? 0 },
            write: { value in
                let (program, arguments) = tool.writeArguments
                return feed(program, arguments, value.bytes, environment: child)
            })
    }

    /// Hands `bytes` to a tool that keeps the clipboard. Both go on in the
    /// background, so only taking the bytes is waited for.
    private static func feed(_ program: String, _ arguments: [String], _ bytes: Data, environment: [String: String]) -> Bool {
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: bytes)
            try input.fileHandleForWriting.close()
        } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Only what the tools need to find the display.
    static func childEnvironment(_ environment: [String: String]) -> [String: String] {
        var child: [String: String] = ["PATH": environment["PATH"] ?? "/usr/bin:/bin"]
        for key in ["DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "XAUTHORITY", "HOME"] {
            if let value = environment[key] { child[key] = value }
        }
        return child
    }

    /// The tool in the usual system folders only, never a PATH entry an
    /// agent could have put first.
    static func find(_ name: String) -> String? {
        for directory in ["/usr/bin", "/bin", "/usr/local/bin"] {
            let candidate = directory + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}
