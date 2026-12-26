import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVPresentation
import RVTheme

/// One line from the box, as far as the terminal cares.
enum BrowserMessage: Equatable {
    case state(agent: String, driver: String)
    case shared(String)
    case unshared
    case forgot(String)
    case error(String)
    case other

    init(_ line: Data) {
        // Pictures are the window's; they are never read here.
        guard line.starts(with: Data(#"{"frame""#.utf8)) == false,
            let message = try? JSONDecoder().decode(JSONValue.self, from: line)
        else {
            self = .other
            return
        }
        if let state = message["state"] {
            self = .state(agent: state["agent"]?.string ?? "", driver: state["driver"]?.string ?? "")
        } else if let site = message["shared"]?.string {
            self = .shared(site)
        } else if message["unshared"] != nil {
            self = .unshared
        } else if let site = message["forgot"]?.string {
            self = .forgot(site)
        } else if let words = message["error"]?.string {
            self = .error(words)
        } else {
            self = .other
        }
    }
}

/// `rv browser` and `rv browser share` while their window is open: the
/// box's lines go to the window, the person's go back, and the terminal
/// says where things stand.
struct BrowserSession {
    private enum Event: Sendable {
        case box(Data)
        case boxEnded(Int32)
        case window(BoxBrowserWindow.Event)
    }

    /// How long the box may take to say its first word.
    static let answerSeconds = 20

    let ask: BrowserCommand.Ask
    /// The helper that carries the box's lines (``BoxBrowser/helperArguments(helper:id:project:)``).
    let helper: [String]
    let shown: String
    let ctx: CommandContext
    var open: @Sendable (URL) -> Bool = ConnectFlow.openInBrowser

    func run() async throws {
        var steps = ProtectScreen(ctx: ctx).steps()
        let ink = steps.ink
        steps.line(ink.header("browser", note: shown))
        steps.line()
        let (events, sink) = AsyncStream.makeStream(of: Event.self)
        let link: BoxBrowserLink
        do {
            link = try BoxBrowserLink(
                arguments: helper, heard: { sink.yield(.box($0)) }, ended: { sink.yield(.boxEnded($0)) })
        } catch {
            try ctx.failError("\(MicroVMHelper.executableName) did not start", commands: ["rv doctor"])
        }
        defer { link.close() }
        guard let window = BoxBrowserWindow(happened: { sink.yield(.window($0)) }), let address = window.address else {
            try ctx.failError("rv couldn't open a port on this Mac for the window", commands: ["rv doctor"])
        }
        defer { window.close() }

        steps.begin("Finding the box's browser")
        let limit = Task {
            try? await Task.sleep(for: .seconds(Self.answerSeconds))
            sink.yield(.boxEnded(BrowserWords.silent))
        }
        defer { limit.cancel() }
        var agent = "", isLive = false
        var site: String? { if case .share(let site) = ask { site } else { nil } }
        for await event in events {
            switch event {
            case .window(.said(let line)):
                link.say(line: line)
            case .window(.opened):
                // Asked for only once the window can show it.
                if let site { link.say("share", site: site) }
            case .window(.closed):
                steps.finish { _ in
                    site == nil ? .done("Closed", detail: "the agent keeps its browser") : .stopped("Nothing was shared: the window was closed")
                }
                if site != nil { throw ExitCode(ExitStatus.stopped.rawValue) }
                return
            case .boxEnded(let status):
                if isLive, status == BrowserWords.silent { continue }
                steps.finish { _ in .none }
                try BrowserWords.ended(status, wasLive: isLive, ask: ask, ctx: ctx)
            case .box(let line):
                window.show(line)
                switch BrowserMessage(line) {
                case .state(let name, _):
                    let named = DisplayedText.field(name)
                    guard isLive == false || named != agent else { continue }
                    agent = named
                    if isLive == false {
                        isLive = true
                        limit.cancel()
                        // Its address says who may look, so it is shown
                        // only when no window could be opened for it.
                        if open(address) == false {
                            steps.finish { _ in .none }
                            steps.line("  Open this in your browser, once:")
                            steps.line("  \(ink.command(address.absoluteString))")
                            steps.line()
                        }
                    }
                    wait(&steps, site: site, agent: agent)
                case .shared(let site):
                    steps.finish { _ in .done("Signed in to \(site)") }
                    steps.detail("\(BrowserWords.who(agent)) can use the site, not read the login")
                    try? await Task.sleep(for: .milliseconds(300))
                    return
                case .unshared:
                    steps.finish { _ in .stopped("Nothing was shared") }
                    throw ExitCode(ExitStatus.stopped.rawValue)
                case .error(let words) where site != nil:
                    // Refused before there was a sign-in to finish.
                    steps.finish { _ in .stopped(DisplayedText.field(words)) }
                    throw ExitCode(ExitStatus.stopped.rawValue)
                case .forgot, .error, .other: continue
                }
            }
        }
    }

    private func wait(_ steps: inout InkSteps, site: String?, agent: String) {
        let who = BrowserWords.who(agent)
        if let site {
            steps.begin(live: { "Sign in to \(site)" }, under: ["in the window that just opened", "", "\(who) is paused until you finish"])
        } else {
            steps.begin(live: { "Live in the window that just opened" }, under: ["take over there, or just watch", "", "Ctrl-C closes it"])
        }
    }
}

enum BrowserWords {
    /// Not an exit status of the helper: it never said anything.
    static let silent: Int32 = -1

    static func who(_ agent: String) -> String { agent.isEmpty ? "the agent" : agent }

    static func isLocal(_ typed: String) -> Bool {
        var name = typed.lowercased()
        for scheme in ["https://", "http://"] where name.hasPrefix(scheme) { name = String(name.dropFirst(scheme.count)) }
        let host = name.prefix { $0 != "/" && $0 != ":" }
        return host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || name.hasPrefix("[::1]")
    }

    /// The project whose box this folder would have.
    static func project(_ directory: String, home: HomeDirectory) -> String? {
        guard case .success(let root) = BoxPlan.projectRoot(
            from: directory, home: BoxRun.canonical(home.rawValue),
            hasGitEntry: { FileManager.default.fileExists(atPath: $0 + "/.git") })
        else { return nil }
        return root
    }

    static func noBox(_ ask: BrowserCommand.Ask, ctx: CommandContext) throws -> Never {
        try ctx.failError(
            "No box is running for this folder", label: ask == .watch ? "Start one, then look again" : "Start one, then share",
            commands: ["rv claude"])
    }

    static func ended(_ status: Int32, wasLive: Bool, ask: BrowserCommand.Ask, ctx: CommandContext) throws -> Never {
        switch status {
        case BoxTurnVerb.notRunningStatus:
            try noBox(ask, ctx: ctx)
        case BoxBrowser.missingStatus:
            try ctx.failError(
                "This box has no browser", label: "Then start the agent again", commands: ["rv claude"],
                detail: ["The browser downloads the first time a box starts; this one started without it."])
        case silent:
            try ctx.failError("The box's browser didn't answer", label: "End the agent and start it again", commands: ["rv claude"])
        default:
            if wasLive { try ctx.failError("The box stopped, and its browser with it", commands: []) }
            try ctx.failError(
                "This box is from before rv had a browser", label: "End the agent and start it again", commands: ["rv claude"])
        }
    }
}
