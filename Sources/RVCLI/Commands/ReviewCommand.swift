import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme

/// `rv review [on | off]`: rv's code review in boxes (``BoxCodeReview``). When
/// a boxed Claude finishes the code for a task, a fresh Opus 5.5 session
/// reviews the whole change and Claude fixes what it finds before it
/// stops. Look: https://claude.ai/artifact/AsuiFNuy4cu4xtDuNSXQR5 (v2).
///
/// It asks nothing: review only adds care, it never loosens a stop. An
/// agent may turn it on; `rv review off` typed by an agent is stopped
/// (`SelfProtectionGuard`), since the code under review is its own. A
/// change reaches boxes started after it; open boxes keep running as they
/// are.
struct ReviewCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "review",
        abstract: "Have Opus 5.5 review a box's finished code before the agent stops."
    )

    @Argument(help: "on or off; nothing shows whether review is on.")
    var words: [String] = []

    func run() throws {
        let home = try CommandContext.requireHome(command: "review")
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let palette = BoxInk.palette(isTerminal: CLIProcess.stdoutIsTTY(), environment: CLIProcess.environment())
        switch ReviewRequest.parse(words) {
        case .failure(let refusal):
            CommandContext.writeStderr(BoxInk.paint(refusal.text, palette: BoxInk.palette(
                isTerminal: CLIProcess.stderrIsTTY(), environment: CLIProcess.environment())))
            throw ExitCode(refusal.exitCode)
        case .success(.show):
            CommandContext.writeStdout(ReviewText.status(
                on: BoxCodeReview.isOn(configDirectory: configDirectory), ink: Ink(palette),
                width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
        case .success(.turn(let on)):
            var steps = InkSteps.stdout(palette: palette)
            let wrote = steps.step(on ? "Turning review on" : "Turning review off", {
                (try? BoxCodeReview.set(on, configDirectory: configDirectory)) != nil
            }, end: { wrote, seconds in
                wrote ? ReviewText.turned(on: on, seconds: seconds, ink: Ink(palette))
                    : .stopped("Review didn't change · \(BoxCodeReview.settingFile(configDirectory: configDirectory).path) can't be written")
            })
            guard wrote else { throw ExitCode(1) }
            for line in ReviewText.after(on: on, ink: Ink(palette)) { steps.line(line) }
        }
    }
}

/// `rv review` as parsed from the words after it.
enum ReviewRequest: Equatable, Sendable {
    case show
    case turn(on: Bool)

    static func parse(_ words: [String]) -> Result<ReviewRequest, BoxRefusal> {
        switch words {
        case []: .success(.show)
        case ["on"]: .success(.turn(on: true))
        case ["off"]: .success(.turn(on: false))
        default: .failure(BoxRefusal(why: "rv review takes on or off.", fix: "rv review on", exitCode: 64))
        }
    }
}

/// The words of `rv review`, from the mockup.
enum ReviewText {
    static let model = "Opus 5.5, high"

    static func turned(on: Bool, seconds: Double, ink: Ink) -> InkStepEnd {
        on ? .done("Review on  " + ink.detail("\(model) · from the next box"), detail: Ink.worthTiming(seconds))
            : .done("Review off  " + ink.detail("from the next box"), detail: Ink.worthTiming(seconds))
    }

    /// What follows the ✓ line.
    static func after(on: Bool, ink: Ink) -> [String] {
        guard on else { return [] }
        return [
            "",
            "  " + ink.detail("When Claude finishes the code for a task in a box, Opus 5.5 reviews the"),
            "  " + ink.detail("whole change and Claude fixes what it finds. Uses your Claude plan."),
            "",
            ink.hint("Turn it off:", command: "rv review off"),
        ]
    }

    /// Bare `rv review`: the header with its pill, what review is, and
    /// the one switch.
    static func status(on: Bool, ink: Ink, width: Int = 80) -> String {
        let word = "review"
        if on {
            return Screen([
                .header(word, pill: .on, right: "\(model) · Claude boxes"), .gap,
                .result(.done, "Review on. Opus 5.5 reviews a box's finished code before Claude stops."), .gap,
                .next("Turn it off", command: "rv review off"),
            ]).render(ink, width: width)
        }
        return Screen([
            .header(word, pill: .off), .gap,
            .result(.off, "Review off."), .gap,
            .next("Have Opus 5.5 review a box's finished code", command: "rv review on"),
        ]).render(ink, width: width)
    }
}
