import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// `rv packs [words]`: the list at a terminal, plain lines elsewhere, and
/// what the person picked.
struct PacksListRun {
    let ctx: CommandContext
    let home: HomeDirectory

    func run(_ typed: String) async throws {
        let screen = ProtectScreen(ctx: ctx)
        let ink = screen.ink
        warnAboutConfig(ink)
        let list: PackToolList
        do {
            list = try PackToolList.load(home: home, onPath: ProtectScreen.onPath)
        } catch {
            try CommandContext.fail(ink.error("rv can't read its packs", commands: ["rv doctor"]))
        }
        let observing = ProtectScreen.observing(home: home)
        if CLIProcess.context == nil, InkPicker.available(environment: CLIProcess.environment()),
           terminalRows(isTerminal: true) >= PacksBrowser.minimumRows,
           terminalColumns(isTerminal: true) >= PacksBrowser.minimumColumns {
            let browser = PacksBrowser(ink: ink, list: list, observing: observing, rule: PacksText.rule(for:))
            try await act(browser.run(typed: typed), list: list, screen: screen)
            return
        }
        if let tool = list.named(typed) {
            CommandContext.writeStdout(PacksText.one(tool, ink: ink).joined(separator: "\n") + "\n")
            return
        }
        let found = list.search(typed)
        guard found.isEmpty == false else {
            CommandContext.writeStdout(PacksText.none(typed, rule: PacksText.rule(for: typed), ink: ink))
            return
        }
        CommandContext.writeStdout(
            PacksText.list(found, in: list, observing: observing, ink: ink).joined(separator: "\n") + "\n")
    }

    /// "Let me pick" of `rv protect found`: the list with `found` marked.
    func pick(_ found: [PackTool], in list: PackToolList, screen: ProtectScreen) async throws {
        guard terminalRows(isTerminal: true) >= PacksBrowser.minimumRows,
              terminalColumns(isTerminal: true) >= PacksBrowser.minimumColumns
        else {
            CommandContext.writeStdout("\n  \(screen.ink.detail("Name the ones you want:"))\n"
                + ProtectRenderer.next("rv protect " + found.map(\.typed).joined(separator: " "), "", screen.ink) + "\n")
            return
        }
        let browser = PacksBrowser(
            ink: screen.ink, list: list, observing: ProtectScreen.observing(home: home), rule: PacksText.rule(for:))
        try await act(browser.run(marked: found.map(\.id)), list: list, screen: screen)
    }

    private func act(_ outcome: PacksBrowser.Outcome, list: PackToolList, screen: ProtectScreen) async throws {
        switch outcome {
        case .left:
            return
        case .turnOn(let tools):
            let targets = tools.map(Self.target)
            if targets.count == 1 {
                try await ProtectFlow.turnOn(targets[0], screen: screen)
            } else {
                try ProtectFlow.turnOn(targets, screen: screen)
            }
        case .open(let tool):
            try await screen.details(Self.target(tool), home: home, limit: nil)
        case .fix(let problem):
            try await Packs.TestPack.parse([problem.label]).run()
        case .rule(let sentence):
            try await ProtectRuleFlow.add(sentence, screen: screen)
        }
    }

    static func target(_ tool: PackTool) -> ProtectTarget {
        ProtectTarget(packID: tool.id, packIDs: tool.packIDs, name: tool.name, tool: tool.typed)
    }

    /// `rv packs aws --json`: the packs of what the search finds, in the
    /// same document.
    static func matching(_ typed: String, in snapshot: PacksListSnapshot, home: HomeDirectory) throws -> PacksListSnapshot {
        let list = try PackToolList.load(home: home, onPath: { _ in false })
        let tools = list.named(typed).map { [$0] } ?? list.search(typed).flatMap(\.hits).map(\.tool)
        let ids = Set(tools.flatMap(\.packIDs))
        var out = snapshot
        out.packs = snapshot.packs.filter { ids.contains($0.id) }
        out.refusedCustomPacks = []
        return out
    }

    /// A `[packs]` section rv can't read, or lines it skips, said first.
    private func warnAboutConfig(_ ink: Ink) {
        let file = ProtectView.tilde(PacksConfigStore.configURL(home: home).path, home: home)
        if (try? PacksConfigStore.load(home: home)) == nil {
            ctx.writeStderr("\(ink.stopped) rv can't read \(file), so every tool it knows is on until you fix or remove it\n")
        } else if let problems = try? PacksFacade.configProblems(home: home), problems.isEmpty == false {
            let count = problems.count == 1 ? "1 line" : "\(problems.count) lines"
            ctx.writeStderr(([("\(ink.watched) \(count) in \(file) \(problems.count == 1 ? "is" : "are") skipped")]
                + problems.flatMap { $0.lines(file: file) }.map { "  " + ink.detail($0) }).joined(separator: "\n") + "\n")
        }
    }
}
