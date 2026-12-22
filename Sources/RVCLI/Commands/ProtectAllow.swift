import ArgumentParser
import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVPacks
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// `rv protect git allow "git push --force"` and its undo, `stop`: one
/// command runs, in this project unless `--everywhere` (Chris, 22 Dec 2026,
/// choice 5). Stored as an allowlist exception for the rule that stops it,
/// held to the repository; the rest of the command line and of the tool
/// still stops (`GatedEvaluate.holdingTheRest`).
enum ProtectAllow {
    static func run(
        _ request: ProtectRequest.OneCommand, target: ProtectTarget, everywhere: Bool, screen: ProtectScreen
    ) async throws {
        let home = try CommandContext.requireHome(command: "protect")
        let folder = CLIProcess.workspacePath()
        let cwd = WorkingDirectory(validating: URL(fileURLWithPath: folder).standardized.path)
        let repo = cwd.flatMap { AlwaysAllowScope.repositoryRoot(of: $0, home: home.rawValue) }
        let ink = screen.ink
        let shown = DisplayedText.field(request.command)
        guard everywhere || repo != nil else {
            try CommandContext.fail(ink.error(
                "This folder isn't in a project, so there is nothing to hold it to. Nothing changed.",
                label: ink.detail("Go to the project, or do it everywhere:"),
                commands: ["rv protect \(target.tool) \(request.allow ? "allow" : "stop") \"\(shown)\" --everywhere"]))
        }
        let place = Place(home: home, cwd: cwd, repo: everywhere ? nil : repo)
        if request.allow {
            try await allow(request.command, target: target, place: place, screen: screen)
        } else {
            try await stop(request.command, target: target, place: place, screen: screen)
        }
    }

    /// Where the exception holds. `repo` nil: everywhere.
    struct Place {
        var home: HomeDirectory
        var cwd: WorkingDirectory?
        var repo: String?

        /// `shop`, or `every project`.
        var name: String { repo.map { DisplayedText.field(PathText.lastComponent($0)) } ?? "every project" }
        var store: AllowlistStore { AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home)) }
    }

    // MARK: Allow

    private static func allow(_ command: String, target: ProtectTarget, place: Place, screen: ProtectScreen) async throws {
        let ink = screen.ink
        let shown = DisplayedText.field(command)
        let name = ProtectView.name(target)
        let entries: [AllowlistEntry]
        switch await exception(for: command, target: target, place: place) {
        case .runs:
            CommandContext.writeStdout("\n\(ink.detail("○")) \(shown) already runs here. Nothing to do.\n")
            return
        case .refused(let why, let next):
            try CommandContext.fail(ink.error("\(why) Nothing changed.", commands: next.map { [$0] } ?? []))
        case .allow(let found):
            entries = found
        }
        guard LoosenRoute.isOwnerTerminal() else {
            let typed = "rv protect \(target.tool) allow \"\(shown)\"" + (place.repo == nil ? " --everywhere" : "")
            try CommandContext.fail(
                ink.error("Only you can let a stopped command run. Nothing changed.", label: ink.detail("Type it yourself:"), commands: [typed]),
                exitCode: OwnerConfirmation.refusalExitCode)
        }
        var steps = screen.steps()
        steps.line(screen.page(target.tool, state: .watching, right: place.repo == nil ? "everywhere" : "\(place.name) only"))
        steps.line()
        steps.line("  " + (isForcePush(entries) ? "Agents can rewrite a branch on GitHub from here."
            : "Agents can run \(shown) in \(place.name)."))
        if isForcePush(entries) {
            steps.detail(place.repo == nil ? "Pushing over main runs too." : "Pushing over main stays stopped.")
        } else if case .rule(let rule)? = entries.first?.selector, let harm = harm(of: rule, home: place.home) {
            steps.detail("It \(harm).")
        }
        steps.line()
        let authorization = try await ProtectFlow.approve(
            "let agents run \(shown) in \(place.name)", sheet: "let agents run \(shown) in \(place.name)",
            refused: "Not approved. \(shown) still stops.", steps: &steps)
        steps.begin("Saving")
        do {
            try ConfigChangeAudit.$authorization.withValue(authorization) { try place.store.allow(entries) }
        } catch ProtectionWriteError.unrecorded(let unrecorded) {
            steps.abandon()
            try ConfigChangeRefusal.fail(command: "protect", unrecorded)
        } catch {
            steps.abandon()
            try CommandContext.fail(ink.error("allowlist.toml can't be read or written. Nothing changed.", commands: ["rv allowlist validate"]))
        }
        steps.finish { _ in .plain("  \(ink.detail("○")) \(shown) runs in \(place.name)") }
        steps.detail("  The rest of \(name) still stops.")
        steps.line()
        steps.line(ProtectRenderer.next(
            "rv protect \(target.tool) stop \"\(shown)\"" + (place.repo == nil ? " --everywhere" : ""), "undo", ink))
    }

    private enum Exception {
        case allow([AllowlistEntry])
        case runs
        case refused(why: String, next: String?)
    }

    /// The exception that lets `command` run, tried first against rv's own
    /// answer: never one that would be saved and still stop.
    private static func exception(for command: String, target: ProtectTarget, place: Place) async -> Exception {
        let name = ProtectView.name(target)
        let verdict = await answer(command, place: place, allowlist: .empty)
        guard case .deny(let deny) = verdict else {
            return verdict == .allow ? .runs : .refused(why: "rv couldn't read that command, so it can't let it run.", next: nil)
        }
        let shown = PackWeek.packRule(deny.ruleID, command: command)
        guard target.packIDs.contains(shown.pack), deny.ruleID == shown else {
            guard target.packIDs.contains(shown.pack) == false, let owner = try? ProtectTools.current(home: place.home).target(shown.pack) else {
                return .refused(why: "That always stops: it isn't one of \(name)'s checks.", next: nil)
            }
            return .refused(
                why: "\(ProtectView.name(owner)) stops that, not \(name).",
                next: "rv protect \(owner.tool) allow \"\(DisplayedText.field(command))\"")
        }
        guard await AlwaysStopped.covers(ShellCommand(rawValue: command), home: place.home, read: {
            await result($0.rawValue, place: place, allowlist: .empty)
        }) == false else {
            return .refused(why: "Wiping your Mac, your home folder or a disk always stops.", next: nil)
        }
        let reason = Self.reason(command, tool: target.tool)
        let now = Date()
        // Files and Disks judge paths, not verbs: their rules cover too
        // much, so only the command as typed is let through.
        let entries: [AllowlistEntry]
        if target.packIDs.contains(where: ProtectFlow.pathTools.contains) {
            let shell = ShellCommand(rawValue: command)
            entries = [AllowlistEntry(
                selector: .exactCommand(EvaluationWorld.matchingView(of: shell)), reason: reason, addedAt: now,
                maskedPayloadDigest: maskedPayloadContentDigest(Normalize.maskedSegments(of: shell)),
                invocationDigest: maskedPayloadContentDigest(Normalize.invocationPrefix(of: shell)), repo: place.repo)]
        } else {
            entries = spellings(of: deny.ruleID).map {
                AllowlistEntry(selector: .rule($0), reason: reason, addedAt: now, repo: place.repo)
            }
        }
        guard await answer(command, place: place, allowlist: AllowlistSnapshot(entries: entries)) == .allow else {
            if isForcePush(entries) {
                return .refused(
                    why: "rv keeps stopping force pushes over main in a project.",
                    next: "rv protect \(target.tool) allow \"\(DisplayedText.field(command))\" --everywhere")
            }
            return .refused(why: "That always stops, or part of it does.", next: nil)
        }
        return .allow(entries)
    }

    /// rv's own answer here, with `allowlist` in place of the owner's.
    private static func answer(_ command: String, place: Place, allowlist: AllowlistSnapshot) async -> Decision {
        await verdict(command, place: place, allowlist: allowlist).decision
    }

    private static func result(_ command: String, place: Place, allowlist: AllowlistSnapshot) async -> EvaluationResult {
        await verdict(command, place: place, allowlist: allowlist).result
    }

    private static func verdict(
        _ command: String, place: Place, allowlist: AllowlistSnapshot
    ) async -> (decision: Decision, result: EvaluationResult) {
        let world = LiveEvaluateWorld(
            home: place.home,
            gated: EvaluationWorld.assemble(home: place.home, snapshots: nil, catalog: nil).withoutJudge(),
            allowlist: { _, _ in allowlist })
        let verdict = await world.peekVerdict(command: ShellCommand(rawValue: command), cwd: place.cwd)
        if case .leanWatched = verdict.disposition { return (.allow, verdict.shown) }
        return (verdict.shown.decision, verdict.shown)
    }

    // MARK: Stop

    private static func stop(_ command: String, target: ProtectTarget, place: Place, screen: ProtectScreen) async throws {
        let ink = screen.ink
        let shown = DisplayedText.field(command)
        let reason = Self.reason(command, tool: target.tool)
        var rules: Set<RuleID> = []
        if case .deny(let deny) = await answer(command, place: place, allowlist: .empty) { rules = Set(spellings(of: deny.ruleID)) }
        let removed: Int
        do {
            removed = try ConfigChangeAudit.$authorization.withValue("owner not asked (tightening: allowlist exception removed)") {
                try place.store.withdraw { entry in
                    guard entry.repo == place.repo else { return false }
                    if case .rule(let rule) = entry.selector { return rules.contains(rule) }
                    return entry.reason == reason
                }
            }
        } catch ProtectionWriteError.unrecorded(let unrecorded) {
            try ConfigChangeRefusal.fail(command: "protect", unrecorded)
        } catch {
            try CommandContext.fail(ink.error("allowlist.toml can't be read or written. Nothing changed.", commands: ["rv allowlist validate"]))
        }
        guard rules.isEmpty == false else {
            // No check of rv's stops it: a sentence can.
            try CommandContext.fail(ink.error(
                "None of \(ProtectView.name(target))'s checks stop \(shown). Nothing changed.",
                label: ink.detail("Say it as a rule:"), commands: ["rv protect \"never run \(shown)\""]))
        }
        CommandContext.writeStdout("\n" + (removed == 0
            ? "\(ink.good("●")) \(shown) already stops in \(place.name). Nothing to do.\n"
            : "\(ink.done) \(shown) stops again in \(place.name)\n"))
    }

    // MARK: What is allowed

    /// "Allowed by you" on a tool's page: every live exception for one of
    /// its rules, and the exact commands let through under its name.
    static func list(home: HomeDirectory, target: ProtectTarget, now: Date, calendar: Calendar = .current) -> [ProtectDetails.Allowed] {
        let store = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
        let entries = store.loadUserSnapshot(workspacePath: nil, now: now).entries.filter { $0.isActive(at: now) }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = calendar.timeZone
        format.dateFormat = "d MMM"
        var seen: Set<String> = []
        return entries.compactMap { entry in
            let typed = command(in: entry.reason, tool: target.tool)
            let shown: String
            switch entry.selector {
            case .rule(let rule):
                guard target.packIDs.contains(rule.pack) else { return nil }
                shown = typed ?? example(of: rule, home: home) ?? rule.pattern
            case .exactCommand(let command):
                guard typed != nil else { return nil }
                shown = command.rawValue
            }
            let place = entry.repo.map { "in \(DisplayedText.field(PathText.lastComponent($0)))" } ?? "everywhere"
            let since = entry.addedAt.timeIntervalSince1970 > 0 ? ", since \(format.string(from: entry.addedAt))" : ""
            let line = ProtectDetails.Allowed(command: ProtectView.oneLine(shown, 40), note: place + since)
            return seen.insert(line.command + line.note).inserted ? line : nil
        }
    }

    /// The command the page's hint offers to allow: Git's force push, else
    /// the tool's first plain stop. None for Files and Disks, where the one
    /// to allow is the person's own.
    static func example(_ target: ProtectTarget, checks: [ProtectDetails.Check]) -> String? {
        if target.packID == .coreGit { return "git push --force" }
        guard target.packIDs.contains(where: ProtectFlow.pathTools.contains) == false else { return nil }
        return checks.first { $0.command.count <= 32 && $0.command.contains("\"") == false }?.command
    }

    // MARK: Helpers

    /// Kept with the exception, so the page can say it in the words typed.
    private static func reason(_ command: String, tool: String) -> String { "rv protect \(tool) allow \"\(command)\"" }

    private static func command(in reason: String, tool: String) -> String? {
        let lead = "rv protect \(tool) allow \""
        guard reason.hasPrefix(lead), reason.hasSuffix("\""), reason.count > lead.count else { return nil }
        return DisplayedText.field(String(reason.dropFirst(lead.count).dropLast()))
    }

    /// `git push --force` and `git push -f` are one command to a person.
    private static func spellings(of rule: RuleID) -> [RuleID] {
        let forcePush = ["push-force-long", "push-force-short"].map { RuleID(pack: .coreGit, pattern: $0) }
        return forcePush.contains(rule) ? forcePush : [rule]
    }

    private static func isForcePush(_ entries: [AllowlistEntry]) -> Bool {
        entries.contains { $0.selector == .rule(RuleID(pack: .coreGit, pattern: "push-force-long")) }
    }

    private static func stop(for rule: RuleID, home: HomeDirectory) -> PackStops.Stop? {
        guard let library = try? PackLibraries.current(home: home), let builtIn = try? PackRegistry.loadAllDocuments() else { return nil }
        return library.allDocuments(builtIn: builtIn).first { $0.id == rule.pack }
            .flatMap { PackStops.of($0).first { $0.id == rule } }
    }

    private static func example(of rule: RuleID, home: HomeDirectory) -> String? { stop(for: rule, home: home)?.shown }

    private static func harm(of rule: RuleID, home: HomeDirectory) -> String? {
        stop(for: rule, home: home).map { DisplayedText.field($0.guidance.harm ?? ProtectView.plainHarm($0.rule.reason, command: $0.command)) }
    }
}
