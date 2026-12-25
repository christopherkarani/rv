import Foundation
import RVDomain
import RVIsolation
import RVPolicy
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private typealias Glyph = CommandVocabulary.Glyph

/// The lighter box: the agent as a program of this Linux machine, inside
/// rv's cage, where the machine can't run the box's virtual machine. It
/// shares the machine's kernel, so rv takes it only when asked: with
/// `--lighter`, or after a yes at the terminal. Nothing remembers the yes.
enum BoxLighter {
    static let flag = "--lighter"

    /// What a start that named no wall gets where the VM can't run.
    enum Offer: Equatable {
        /// These words, then ``question``.
        case ask(String)
        case refuse(BoxRefusal)
    }

    /// - `cage`: the Landlock ABI the lighter box would run under, or why it
    ///   can't run either.
    /// - `again`: the command that takes the lighter box without a question.
    static func offer(
        vm: BoxAgentPreflightResult, cage: Result<Int, LinuxWallChoice.NoWall>, isTerminal: Bool, agent: String,
        again: String
    ) -> Offer {
        switch cage {
        case .failure(.cageAsRoot):
            var refusal = BoxPlan.noBoxHere(vm)
            refusal.fix = "an ordinary account, not root, can use rv's lighter box here"
            return .refuse(refusal)
        case .failure:
            return .refuse(BoxPlan.noBoxHere(vm))
        case .success where isTerminal == false:
            var refusal = BoxPlan.noBoxHere(vm)
            refusal.fix = "a lighter box, which shares this machine's kernel, can: \(again)"
            return .refuse(refusal)
        case .success(let abi):
            return .ask(words(vm: vm, abi: abi, agent: agent))
        }
    }

    /// What the owner reads before the question.
    static func words(vm: BoxAgentPreflightResult, abi: Int, agent: String) -> String {
        var lines = ["\(Glyph.watched.rawValue) This machine can't run rv's virtual machine: \(vm.reason)."]
        if let fix = vm.fix { lines.append("  \(Glyph.next.rawValue) \(fix)") }
        lines += [
            "",
            "  \(DisplayedText.field(agent)) can run in a lighter box instead.",
            "  It can't write outside its copy of the project, and it reaches the internet only through rv.",
            "  It shares this machine's kernel, so a kernel bug could let it out.",
            "  It can read system files such as /etc, and see some details of what else is running.",
        ]
        lines += LinuxAgentCageGap.open(atABI: abi).map { "  " + sentence($0) }
        return lines.joined(separator: "\n") + "\n\n"
    }

    /// What an older kernel leaves open, as a sentence for the owner.
    static func sentence(_ gap: LinuxAgentCageGap) -> String {
        switch gap {
        case .deviceIoctl: "On this kernel (older than 6.10) it can also control the devices it may open."
        }
    }

    static let question = "  Start the lighter box this time? [y/N] "

    /// Only a yes.
    static func accepts(_ answer: String?) -> Bool {
        ["y", "yes"].contains(answer?.trimmingCharacters(in: .whitespaces).lowercased() ?? "")
    }

    /// The owner said no, or nothing.
    static let declined = BoxRefusal(why: "Nothing was started.", fix: "see what the full box needs: rv doctor")

    /// `--lighter` where the cage can't run.
    static func refusal(_ reason: LinuxWallChoice.NoWall) -> BoxRefusal {
        let fix =
            switch reason {
            case .cageAsRoot: "run rv from an ordinary account"
            case .cageHelperUnavailable: "reinstall rv: curl -fsSL https://rykanv.com/install | sh"
            case .noLandlock, .landlockTooOld, .noSocketFilter, .connectorBlocked: "rv doctor"
            }
        return BoxRefusal(why: "The lighter box can't start here: \(reason.summary).", fix: fix)
    }

    /// `--lighter` on a Mac.
    static let needsLinux = BoxRefusal(
        why: "The lighter box is for Linux machines.", fix: "rv box --help", exitCode: 64)

    /// Under the network line of `rv box`.
    static let wallLine =
        "  \(Glyph.watched.rawValue) wall      a lighter box: it shares this machine's kernel"
}

extension BoxPlan {
    /// `rv box --lighter …` for the words after `rv box`.
    static func lighterCommand(_ captured: [String], profile: String?) -> String {
        guard case .success(let target) = target(captured) else { return "rv box " + BoxLighter.flag }
        return invocation(wall: .lighter, target: target, profile: profile)
    }
}

extension BoxRun {
    /// The wall a box gets on this Linux machine, before anything is
    /// downloaded or copied: the VM, or the lighter box when the owner asks
    /// for it, now or with `--lighter`. Refuses otherwise. `beforeAsking`
    /// clears the screen's last line for a question or a refusal.
    static func linuxWall(
        project: String, agent: String, linux: Bool, lighter: Bool, again: String, beforeAsking: () -> Void
    ) throws -> BoxWall {
        if lighter {
            guard isOpen(.cageFallback) else {
                beforeAsking()
                try refuse(BoxPlan.linuxHostRefusal)
            }
            if case .failure(let reason) = lighterBox() {
                beforeAsking()
                try refuse(BoxLighter.refusal(reason))
            }
            return .lighter
        }
        guard let home = passwdHome() else { try refuse(BoxPlan.missingFolder) }
        let preflight = BoxAgentPreflight.check(
            project: project, configDirectory: RVPolicyPaths.configDirectory(home: home),
            helperInstalled: MicroVMHelper.locate(workspace: project) != nil, agent: agent)
        if preflight.microVM { return .linux }
        beforeAsking()
        guard linux == false, isOpen(.cageFallback) else { try refuse(BoxPlan.noBoxHere(preflight)) }
        let isTerminal = isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
        switch BoxLighter.offer(vm: preflight, cage: lighterBox(), isTerminal: isTerminal, agent: agent, again: again) {
        case .refuse(let refusal):
            try refuse(refusal)
        case .ask(let words):
            _ = tcflush(STDIN_FILENO, TCIFLUSH)
            writeStderr(words + BoxLighter.question)
            guard BoxLighter.accepts(readLine()) else { try refuse(BoxLighter.declined) }
            return .lighter
        }
    }

    private static func lighterBox() -> Result<Int, LinuxWallChoice.NoWall> {
        #if os(Linux)
        LinuxWallChoice.cage(LinuxHostProbe.facts(.live()))
        #else
        .failure(.cageHelperUnavailable)
        #endif
    }
}
