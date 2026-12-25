#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization

/// One line from rv to the person, outside any terminal: Notification Center
/// on a Mac, the desktop's own notices on Linux.
///
/// The text is an argument of the system's tool, never part of a script or a
/// shell line. A notice that can't show changes nothing and says nothing:
/// what it tells is also in `rv log`, `rv usage` or `rv doctor`.
package enum DesktopNotice {
    static let title = "rv"
    private static let longest = 400

    /// Shows `text` and does not wait for it.
    package static func post(_ text: String) {
        guard let process = process(text) else { return }
        run(process)
    }

    /// For a program that ends right after, and may take what it started
    /// along (a systemd unit does): waits until the tool is done, `seconds`
    /// at most, and then stops it.
    package static func postAndWait(_ text: String, atMost seconds: Double) {
        guard let process = process(text), (try? process.run()) != nil else { return } // swallow: see above
        let deadline = ContinuousClock.now + .seconds(seconds)
        while process.isRunning, ContinuousClock.now < deadline { usleep(50_000) }
        if process.isRunning { process.terminate() }
    }

    // MARK: The tool's run

    struct Launch: Equatable {
        var program: String
        var arguments: [String]
        /// Nil: this program's own.
        var environment: [String: String]?
    }

    static func onMac(_ text: String) -> Launch {
        Launch(
            program: "/usr/bin/osascript",
            arguments: [
                "-e", "on run argv",
                "-e", "display notification (item 1 of argv) with title \"\(title)\"",
                "-e", "end run",
                plain(text),
            ])
    }

    /// Nil without libnotify's `notify-send`, and without a desktop session.
    static func onLinux(
        _ text: String, bus: [String: String]?,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> Launch? {
        let program = "/usr/bin/notify-send"
        guard let bus, isExecutable(program) else { return nil }
        return Launch(
            program: program, arguments: ["--app-name=\(title)", "--", title, markup(plain(text))],
            environment: bus.merging(["PATH": "/usr/bin:/bin", "LC_ALL": "C.UTF-8"]) { $1 })
    }

    /// One line without control characters.
    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(longest).map {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: " "
            default: $0
            }
        }))
    }

    /// `text` as itself in a notice's body, where `<`, `>` and `&` are markup
    /// and `notify-send` reads `\` as the start of an escape.
    private static func markup(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\\", with: "\\\\")
    }

    private static func process(_ text: String) -> Process? {
        #if os(macOS)
        let launch: Launch? = onMac(text)
        #else
        let launch = onLinux(
            text, bus: SessionBus.variables(in: ProcessInfo.processInfo.environment, uid: UInt32(getuid())))
        #endif
        guard let launch else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.program)
        process.arguments = launch.arguments
        if let environment = launch.environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    // MARK: Runs nobody waits for

    /// Started processes, each held from its start to its exit.
    private static let running = Mutex<[ObjectIdentifier: Process]>([:])

    /// How many are still held.
    static var runningCount: Int { running.withLock { $0.count } }

    /// Starts `process` without waiting, holding it until it exits so
    /// nothing is torn down while it runs.
    static func run(_ process: Process) {
        let key = ObjectIdentifier(process)
        running.withLock { $0[key] = process }
        process.terminationHandler = { finished in
            _ = running.withLock { $0.removeValue(forKey: ObjectIdentifier(finished)) }
        }
        do {
            try process.run()
        } catch {
            _ = running.withLock { $0.removeValue(forKey: key) }
        }
    }
}
