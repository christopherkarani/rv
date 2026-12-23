import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVPresentation
import RVTheme

/// `rv browser`: the screen of the browser in this folder's box, live in a
/// window of the person's own browser, to watch or take over.
/// `rv browser share <site>` signs that browser in to one site by hand;
/// `rv browser forget <site>` signs it out and deletes the login. As the
/// approved page draws them
/// (https://claude.ai/artifact/XRY74xZsRqgeEgpKReUGsj, 23 Dec 2026).
///
/// Watching and sharing are the person's, at a terminal: the window can do
/// anything in the box's browser that they can.
struct BrowserCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "browser",
        abstract: "Watch the box's own browser, take over, or sign it in to a site."
    )

    @Argument(help: "share <site> or forget <site>. Nothing: open the live screen.")
    var words: [String] = []

    enum Ask: Equatable {
        case watch
        case share(String)
        case forget(String)
    }

    static func ask(_ words: [String]) throws(CLIUsageError) -> Ask {
        let examples = ["rv browser", "rv browser share staging.shop.com", "rv browser forget staging.shop.com"]
        guard let verb = words.first else { return .watch }
        guard verb == "share" || verb == "forget", words.count <= 2 else {
            throw CLIUsageError("rv browser doesn't know \"\(DisplayedText.field(words.joined(separator: " ")))\".", examples: examples)
        }
        guard words.count == 2 else {
            throw CLIUsageError("Name the site to \(verb).", examples: ["rv browser \(verb) staging.shop.com"])
        }
        guard let site = BoxBrowser.site(words[1]) else {
            if BrowserWords.isLocal(words[1]) {
                throw CLIUsageError(
                    "Your own localhost pages need no sharing: take over in rv browser and sign in there.", examples: ["rv browser"])
            }
            throw CLIUsageError(
                "\(DisplayedText.field(words[1])) isn't a website's name.", examples: ["rv browser \(verb) staging.shop.com"])
        }
        return verb == "share" ? .share(site) : .forget(site)
    }

    func run() async throws {
        let ask = try Self.ask(words)
        let ctx = CommandContext.current(command: "browser", json: false, robot: false, plain: false, noColor: false)
        guard let home = BoxRun.passwdHome(),
            let directory = BoxRun.workingDirectory(
                current: FileManager.default.currentDirectoryPath, shellPWD: CLIProcess.environment()["PWD"], resolve: BoxRun.canonical)
        else { try ctx.requireHome(); return }
        if case .forget(let site) = ask {
            try await BrowserForget.run(site, directory: directory, home: home, ctx: ctx)
            return
        }
        guard CLIProcess.stdinIsTTY(), CLIProcess.stdoutIsTTY() else {
            try ctx.failError(
                "The box's browser is yours to watch, in your own terminal", label: "Type it there",
                commands: [(["rv browser"] + words).joined(separator: " ")], exitCode: OwnerConfirmation.refusalExitCode)
        }
        guard let box = UndoTurns.target(cwd: directory) else { try BrowserWords.noBox(ask, ctx: ctx) }
        let shown = DisplayedText.field(BoxPlan.displayPath(box.project, home: BoxRun.canonical(home.rawValue)))
        guard let helper = MicroVMHelper.locate(workspace: box.project) else {
            try ctx.failError("\(MicroVMHelper.executableName) isn't installed next to rv", commands: ["rv doctor"])
        }
        try await BrowserSession(
            ask: ask, helper: BoxBrowser.helperArguments(helper: helper, id: box.id, project: box.project), shown: shown, ctx: ctx
        ).run()
    }
}

/// `rv browser forget <site>`: through the box when its browser runs, which
/// signs its open pages out too; else the login is taken out of rv's file.
enum BrowserForget {
    static func run(_ site: String, directory: String, home: HomeDirectory, ctx: CommandContext) async throws {
        let box = UndoTurns.target(cwd: directory)
        guard let project = box?.project ?? BrowserWords.project(directory, home: home),
            let id = box?.id ?? BoxProjectIdentity.id(forCanonicalProject: project)
        else { try ctx.failError("This folder can't have a box, so it has no logins", commands: []) }
        let store = BoxBrowserLoginStore(stateRoot: MicroVMHelper.stateRoot(home: home.rawValue), project: id)
        let held = store.sites
        guard held.contains(site) else {
            try ctx.failError(
                "This project has no login for \(site)", label: held.isEmpty ? nil : "It has",
                commands: held.map { "rv browser forget \($0)" }, exitCode: ExitStatus.notFound.rawValue)
        }
        let went = await throughTheBox(site, box: box)
        let done = went || store.set(site, login: nil)
        guard done else { try ctx.failError("rv couldn't delete the login", commands: ["rv doctor"]) }
        CommandContext.writeStdout("\(ProtectScreen(ctx: ctx).ink.done) Signed out and deleted\n")
    }

    /// False when no box with a browser runs, or it did not answer.
    private static func throughTheBox(_ site: String, box: (project: String, id: BoxProjectID)?) async -> Bool {
        guard let box, let helper = MicroVMHelper.locate(workspace: box.project) else { return false }
        let (lines, sink) = AsyncStream.makeStream(of: Data.self)
        guard let link = try? BoxBrowserLink(
            arguments: BoxBrowser.helperArguments(helper: helper, id: box.id, project: box.project),
            heard: { sink.yield($0) }, ended: { _ in sink.finish() })
        else { return false }
        defer { link.close() }
        link.say("forget", site: site)
        // A box that says nothing is not waited for: its login file goes,
        // and its browser starts without the login next time.
        let limit = Task {
            try? await Task.sleep(for: .seconds(15))
            sink.finish()
        }
        defer { limit.cancel() }
        for await line in lines where BrowserMessage(line) == .forgot(site) { return true }
        return false
    }
}
