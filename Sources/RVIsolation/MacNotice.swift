import Foundation

/// A yes/no question in a macOS alert. The buttons name what they do.
package struct MacQuestion: Equatable, Sendable {
    package var title: String
    package var body: String
    package var no: String
    package var yes: String

    package init(title: String, body: String, no: String, yes: String) {
        self.title = title
        self.body = body
        self.no = no
        self.yes = yes
    }
}

/// rv's own pop-ups and banners on macOS. They come from a small app inside
/// RVApprovals.app (`rv-notice`), because macOS takes the name and icon of
/// an alert or a notification from the app that posts it. Without that app
/// (an older or partial install) `osascript` shows the same words.
///
/// Texts always travel as `argv`, never inside a script.
package enum MacNotice {
    /// Home-relative path of the app's executable. RVApprovals.app is
    /// already guarded, installed, shelved and removed as one bundle.
    package static let appExecutable =
        "Applications/RVApprovals.app/Contents/Helpers/rv.app/Contents/MacOS/rv-notice"

    package struct Command: Equatable, Sendable {
        package var executable: String
        package var arguments: [String]
    }

    /// Seconds a question waits before it closes unanswered.
    package static let giveUpSeconds = 120

    /// The app's question. It prints `yes`, `no` or `none`.
    package static func ask(_ question: MacQuestion, home: String) -> Command {
        Command(
            executable: executable(home: home),
            arguments: ["ask", question.title, question.body, question.no, question.yes])
    }

    /// The same question without the app. The default button is the no, so
    /// a stray Return never lets anything in.
    package static func fallbackAsk(_ question: MacQuestion) -> Command {
        Command(
            executable: "/usr/bin/osascript",
            arguments: ["-e", fallbackAskScript, "--", question.title, question.body, question.no, question.yes])
    }

    static let fallbackAskScript = """
        on run argv
          set n to item 3 of argv
          set y to item 4 of argv
          set r to display alert (item 1 of argv) message (item 2 of argv) buttons {n, y} ¬
            default button n giving up after \(giveUpSeconds)
          if gave up of r then return "none"
          if button returned of r is y then return "yes"
          if button returned of r is n then return "no"
          return "none"
        end run
        """

    /// A Notification Center banner titled rv.
    package static func banner(
        _ text: String, home: String,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> Command {
        let app = executable(home: home)
        if isExecutable(app) { return Command(executable: app, arguments: ["notify", text]) }
        return Command(
            executable: "/usr/bin/osascript",
            arguments: [
                "-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"rv\"",
                "-e", "end run", "--", text,
            ])
    }

    /// `command` as a process with every stream closed.
    package static func process(_ command: Command) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// What came back from a question: nil when the program failed (then the
    /// fallback asks), otherwise its answer.
    package enum Answer: Equatable, Sendable {
        case yes
        case no
        /// It closed unanswered, or printed something unexpected.
        case unanswered
    }

    package static func answer(output: String, exitStatus: Int32) -> Answer? {
        guard exitStatus == 0 else { return nil }
        switch output.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "yes": return .yes
        case "no": return .no
        default: return .unanswered
        }
    }

    private static func executable(home: String) -> String { "\(home)/\(appExecutable)" }
}
