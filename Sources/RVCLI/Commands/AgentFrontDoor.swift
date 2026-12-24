import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVPresentation
import RVSecrets
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `rv claude`, `rv codex`, `rv agy`, `rv pi` (plan piece 6.1): the agent in a box
/// for this project, with rv holding its login. Every word after the name
/// goes to the agent; `rv box claude` is the same launch spelled long.
/// The functional core is here; `BoxRun` launches.
enum BoxAgentFrontDoor {
    /// The program a box runs for an agent word: `antigravity` is `agy`,
    /// `open-code` is `opencode`.
    static func executableName(_ word: String) -> String {
        switch BoxAgentLogin(agentName: word) {
        case .agy?: "agy"
        case .opencode?: "opencode"
        default: word
        }
    }

    /// The hook host of an agent word the hook table spells differently:
    /// `agy` is Antigravity, `open-code` is OpenCode.
    static func hook(_ word: String) -> HookHost? {
        switch BoxAgentLogin(agentName: word) {
        case .agy?: .antigravity
        case .opencode?: .opencode
        default: nil
        }
    }

    /// The agent's argv for a box launch of `name`: the no-prompt flag
    /// (piece 6.2) for Claude, Codex, Antigravity and OpenCode, `--offline`
    /// for Pi (no prompts to turn off), else as typed. The Linux VM always
    /// stages the agent's box home; the cage only with a profile, and the
    /// macOS VM never, so those keep Claude's flag.
    static func arguments(_ name: String, user: [String], wall: BoxWall = .cage) -> [String] {
        guard let agent = BoxAgentLogin(agentName: name) else { return user }
        return BoxAgentMode.arguments(agent, user: user, homeStaged: wall == .linux)
    }

    /// The wall an agent launch gets, and the lines that say why.
    /// - `requested`: `--linux` / `--mac`, or nil.
    /// - `preflight`: the micro-VM check, or nil when it was not run.
    /// - `macOnly`: what makes the project Mac-only, or nil.
    ///
    /// The micro-VM when the preflight says it can run here, else the cage
    /// (lean defaults on the micro-VM's side are rv's cage here, since a
    /// box with rv's walls is always on offer). A Mac-only project takes
    /// the cage whatever the preflight says, and the line names why.
    static func wall(
        requested: BoxWall?, preflight: BoxAgentPreflightResult?, macOnly: MacOnlyProject.Evidence?
    ) -> (wall: BoxWall, lines: [String]) {
        if let requested {
            let choice = BoxPlan.wallChoice(requested: requested, macOnly: macOnly, fallback: .cage)
            return (choice.wall, choice.line.map { [$0] } ?? [])
        }
        let fallback: BoxWall = preflight?.microVM == true ? .linux : .cage
        let choice = BoxPlan.wallChoice(requested: nil, macOnly: macOnly, fallback: fallback)
        if let line = choice.line { return (choice.wall, [line]) }
        return (choice.wall, preflight.map { ["  \($0.line)"] } ?? [])
    }

    /// The lines under the header before the sign-in: why the micro-VM was
    /// not taken (one dim line), the Mac-only note, and with `--verbose` the
    /// preflight's full line. Nothing when the micro-VM was taken.
    static func frontDoorLines(
        choice: (wall: BoxWall, lines: [String]), preflight: BoxAgentPreflightResult?, verbose: Bool, palette: Palette
    ) -> [String] {
        if verbose { return choice.lines.map { $0 + "\n" } }
        if let preflight, preflight.microVM == false, choice.wall != .linux, preflight.reason.isEmpty == false,
            choice.lines.allSatisfy({ $0.hasPrefix("  box:") })
        {
            return [BoxFrontDoorLines.fallbackLine(wall: choice.wall, reason: preflight.reason, palette: palette)]
        }
        return choice.lines.filter { $0.hasPrefix("  box:") == false }.map { $0 + "\n" }
    }

    /// The facts the start line names. `held`: the secrets the profile
    /// stages (the agent's login, git's and gh's keys).
    /// `project` is shown on the line only when it is not `directory`, the
    /// folder the command started in (`~/mono` for a run in `~/mono/app`).
    static func startSummary(
        agent: String, wall: BoxWall, held: [String], servers: [String], keys: BoxKeyCount?,
        started: ContinuousClock.Instant, project: String? = nil, directory: String? = nil, home: String? = nil
    ) -> BoxStartSummary {
        let github: Set<String> = [BoxGitAccess.secretName, BoxGitHubAPI.secretName]
        let place = project.flatMap { project in project == directory ? nil : BoxPlan.displayPath(project, home: home) }
        let logins = held.filter { github.contains($0) == false }
        return BoxStartSummary(
            agent: agent, place: place, servers: wall == .linux ? servers : [], github: held.contains { github.contains($0) },
            logins: logins.count, maskedKeys: keys, started: started,
            folder: project.map { BoxPlan.displayPath($0, home: home) }, loginNames: logins)
    }

    /// What a VM launch runs: the image, and the command inside it.
    struct VMLaunch: Equatable {
        var options: MicroVMLaunchOptions?
        var executable: String
        var arguments: [String]
    }

    /// The VM side of `launch`: an agent in the Linux micro-VM boots rv's
    /// agent image and runs the image's own binary by its guest path (what
    /// the supervisor reads as a box seat: the project's warm VM, its home
    /// and build disks). Anything else boots the wall's own image and runs
    /// the command as `BoxPlan` resolved it.
    static func vmLaunch(wall: BoxWall, executable: String, arguments: [String]) -> VMLaunch {
        let unchanged = VMLaunch(options: wall.microVM, executable: executable, arguments: arguments)
        guard wall == .linux, let agent = BoxAgentLaunchStaging.agent(executable: executable, arguments: arguments),
            let options = MicroVMLaunchOptions(image: BoxAgentImage.current.reference),
            let binary = BoxAgentImage.current.agents.first(where: { BoxAgentLogin(agentName: $0.command) == agent })
        else { return unchanged }
        // `/usr/bin/env claude …` becomes `/usr/local/bin/claude …`.
        let rest = PathText.lastComponent(executable) == "env" ? Array(arguments.dropFirst()) : arguments
        return VMLaunch(options: options, executable: binary.guestPath, arguments: rest)
    }

    /// The project an agent's box is for. Home, root and folders above home
    /// refuse before the sign-in, with the step that names this agent's
    /// command: preflighting home instead would find rv's own helpers inside
    /// it and blame a missing `rv-microvm`.
    static func projectRoot(
        agent: String, directory: String, home: String?, hasGitEntry: (String) -> Bool
    ) -> Result<String, BoxRefusal> {
        // A `.rv-saved-*` folder is the real project an open (or orphaned)
        // box moved aside. Boxing it again moves it once more and copies
        // all of it, build output included, into a second box.
        if directory.split(separator: "/").contains(where: { $0.hasPrefix(".rv-saved-") }) {
            return .failure(BoxRefusal(
                why: "This folder is a project another box set aside, so it can't be a box itself.",
                fix: "run rv \(agent) in the project folder itself; rv box list shows the box that holds it"))
        }
        return BoxPlan.projectRoot(from: directory, home: home, hasGitEntry: hasGitEntry).mapError { refusal in
            guard refusal.fix == BoxPlan.elsewhere else { return refusal }
            var named = refusal
            named.fix = "cd into a project folder, then run rv \(agent) again"
            return named
        }
    }

    /// Codex starts a detached app-server from its home, which the cage
    /// never lets run ("failed to spawn detached app-server process");
    /// in the cage it runs without one.
    /// Codex before the daemon (0.142) refuses the flag, so it is added
    /// only when `knowsNoDaemon` says this Codex lists it.
    static func cageArguments(
        agent: String, wall: BoxWall, arguments: [String], knowsNoDaemon: () -> Bool = codexKnowsNoDaemon
    ) -> [String] {
        guard agent == "codex", wall == .cage, arguments.contains("--no-daemon") == false, knowsNoDaemon()
        else { return arguments }
        return ["--no-daemon"] + arguments
    }

    /// Whether the Codex on PATH lists `--no-daemon` in its help (at most
    /// two seconds; no answer is no).
    static func codexKnowsNoDaemon() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["codex", "--help"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let finished = DispatchSemaphore(value: 0)
        let text = Locked(Data())
        DispatchQueue.global().async {
            text.set(output.fileHandleForReading.readDataToEndOfFile().prefix(256 * 1024))
            finished.signal()
        }
        guard finished.wait(timeout: .now() + 2) == .success else {
            process.terminate()
            return false
        }
        process.waitUntilExit()
        return String(decoding: text.value, as: UTF8.self).contains("--no-daemon")
    }

    /// This window's folder is gone and its shell names none: rv cannot
    /// tell which project is meant.
    static func folderGone(agent: String) -> BoxRefusal {
        BoxRefusal(
            why: "This window's folder no longer exists, so rv can't tell which project to box.",
            fix: "cd into the project folder, then run rv \(agent) again")
    }

    /// `rv claude …` as the `rv box` words it stands for.
    static func boxWords(agent: String, arguments: [String]) -> [String] {
        [agent, "--"] + arguments
    }

    /// Launches `agent` in a box: picks the wall when no flag did, prints
    /// its line, then runs exactly as `rv box` does.
    static func run(
        agent word: String, arguments: [String], linux: Bool = false, mac: Bool = false, profile: String? = nil,
        verbose: Bool = false
    ) async throws {
        #if !os(macOS)
        try BoxRun.refuse(BoxPlan.linuxHostRefusal)
        #else
        let started = ContinuousClock.now
        // `rv claude --linux` (and --mac, --verbose, --profile) are rv's own
        // words, never the agent's: rv's own lines have named them.
        var arguments = arguments
        var linux = linux
        var mac = mac
        var verbose = verbose
        var profile = profile
        let own = BoxAgentFlags.take(arguments)
        arguments = own.rest
        linux = linux || own.linux
        mac = mac || own.mac
        verbose = verbose || own.verbose
        profile = profile ?? own.profile
        var line: InkLiveLine?
        var steps: BoxStartSteps?
        defer { line?.stop() }
        var signedIn = false
        var firstStart = false
        var summary: BoxStartSummary?
        // A window whose folder rv replaced (an older box's mount over the
        // project, since taken down) has no current folder; the shell's
        // PWD still names the project. rv works there, as `rv box` does,
        // instead of skipping the micro-VM check and landing in the cage.
        let directory = BoxRun.workingDirectory(
            current: FileManager.default.currentDirectoryPath, shellPWD: CLIProcess.environment()["PWD"],
            resolve: BoxRun.canonical)
        if mac == false, directory == nil { try BoxRun.refuse(folderGone(agent: word)) }
        if let directory, BoxRun.canonical(FileManager.default.currentDirectoryPath) != directory {
            FileManager.default.changeCurrentDirectoryPath(directory)
        }
        if mac == false, let directory, let home = BoxRun.passwdHome() {
            let found = projectRoot(
                agent: word, directory: directory, home: BoxRun.canonical(home.rawValue),
                hasGitEntry: { FileManager.default.fileExists(atPath: $0 + "/.git") })
            let project: String
            switch found {
            case .success(let root): project = root
            case .failure(let refusal): try BoxRun.refuse(refusal)
            }
            let palette = BoxInk.palette(
                isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment())
            // Never set up on this machine: setup runs itself first.
            await AgentFirstSetup.runIfNeeded(home: home, palette: palette)
            // From here until the agent draws, the live region is always on
            // screen; anything said or asked steps it aside first.
            let live = InkLiveLine.start(
                BoxStartSteps.checkingMac, palette: palette, isTerminal: isatty(STDERR_FILENO) == 1)
            line = live
            let ink = Ink(palette)
            let shownProject = DisplayedText.field(BoxPlan.displayPath(project, home: BoxRun.canonical(home.rawValue)))
            let stepLines = BoxStartSteps(
                line: live, ink: ink, header: BoxStartSteps.header(agent: word, shownPath: shownProject, ink: ink))
            steps = stepLines
            // The header is the first line of every start; what is said
            // or asked next goes under it.
            stepLines.showHeader()
            stepLines.begin("Mac", InkLiveRow(BoxStartSteps.checkingMac))
            let macBegan = ContinuousClock.now
            // Counted while the rest starts; the line takes it when ready.
            let keys = BoxKeyCount.start(project: project)
            let requested: BoxWall? = linux ? .linux : nil
            let preflight = requested == nil
                ? BoxAgentPreflight.check(
                    project: project, configDirectory: RVPolicyPaths.configDirectory(home: home),
                    helperInstalled: MicroVMHelper.locate(workspace: project) != nil, agent: word)
                : nil
            let choice = wall(
                requested: requested, preflight: preflight,
                macOnly: MacOnlyProject.scan(project: URL(fileURLWithPath: project, isDirectory: true)))
            let macSeconds = BoxRun.seconds(since: macBegan)
            for text in frontDoorLines(choice: choice, preflight: preflight, verbose: verbose, palette: palette) {
                live.say(text)
            }
            linux = choice.wall == .linux
            arguments = cageArguments(agent: word, wall: choice.wall, arguments: arguments)
            // These can ask a question (a large copy, a first sign-in, an
            // MCP confirmation): the spinner steps aside while they run.
            live.pause()
            do {
                try confirmLargeCopy(project: project, agent: word, home: home)
            } catch {
                live.stop()
                throw error
            }
            let wiringBegan = ContinuousClock.now
            let wired = wireLogins(
                agent: word, wall: choice.wall, project: project, profile: profile, home: home, verbose: verbose)
            firstStart = wired.signedIn
            signedIn = true
            if BoxAgentLogin(agentName: word) == .codex {
                let environment = SecretsEnvironment.live(home: home)
                var refused = false
                if case .success(let configuration) = SecretsRun.configuration(environment) {
                    refused = LoginCodexChatGPT.refused(configuration: configuration, environment: environment)
                }
                if let refusal = LoginCodexChatGPT.codexRefusal(held: wired.held, refused: refused) {
                    live.stop()
                    try BoxRun.refuse(refusal)
                }
            }
            let agent = BoxAgentLogin(agentName: word)
            if agent == .opencode, let text = OpenCodeBoxLines.pluginOffLine(project: project, palette: palette) {
                FileHandle.standardError.write(Data(text.utf8))
            }
            // What the box starts without is named under Ready.
            var leftOut: [BoxLeftOut] = []
            if choice.wall == .linux, let agent, let note = BoxSkillsLine.once(
                agent: agent, hostHome: home.rawValue,
                configDirectory: SecretsEnvironment.live(home: home).configDirectory)
            {
                leftOut.append(note)
            }
            let keysSeconds = BoxRun.seconds(since: wiringBegan)
            let own = choice.wall != .mac
                ? agent.map { projectKeys(agent: $0, project: project, held: wired.held, home: home) } : nil
            func facts(servers: [String]) -> BoxStartSummary {
                var summary = startSummary(
                    agent: word, wall: choice.wall, held: wired.held, servers: servers, keys: keys,
                    started: started, project: project, directory: directory, home: BoxRun.canonical(home.rawValue))
                summary.projectKeys = own?.ready ?? 0
                summary.missingKeys = own?.missing ?? []
                return summary
            }
            // Any question has been asked: from here the steps can fold.
            live.resume()
            live.mark()
            if choice.wall == .linux {
                stepLines.done("Mac", BoxStartSteps.macDetail, seconds: macSeconds, short: "ready for boxes")
            } else {
                stepLines.drop("Mac")
            }
            let keyFacts = facts(servers: [])
            let keyCount = keyFacts.logins + keyFacts.projectKeys + (keyFacts.maskedKeys?.value(waitingMilliseconds: 150) ?? 0)
            let missing = BoxStartLine.missingWords(keyFacts)
            stepLines.done(
                "Keys", BoxStartLine.keysDetail(keyFacts, keys: keyCount), seconds: keysSeconds,
                short: BoxStartLine.keysDetail(keyFacts, keys: keyCount, short: true),
                note: missing.map { _ in "\(word) starts either way" }, amber: missing)
            // The pickup only asks in a window of its own: its spinner stays,
            // and a line it says lands above the rows.
            let mcpBegan = ContinuousClock.now
            var off: [String] = []
            if choice.wall == .linux, let agent {
                stepLines.begin("MCP", InkLiveRow("picking up your MCP servers"))
                off = await BoxMCPPickup.run(
                    environment: MCPEnvironment.live(home: home), agent: agent, palette: palette,
                    say: { text in
                        live.say(text.replacingOccurrences(of: "\n", with: "\r\n"))
                        live.resume()
                    },
                    leftOut: { leftOut.append($0) })
            }
            let mcpSeconds = BoxRun.seconds(since: mcpBegan)
            let bridged = choice.wall == .linux
                ? agent.map { BoxMCPBridge.bridgeable(hostHome: home.rawValue, agent: $0, project: project) } ?? [] : []
            if choice.wall == .linux, let note = BoxMCPPickup.heldNote(
                BoxMCPBridge.canTurnOn(hostHome: home.rawValue, project: project),
                configDirectory: MCPEnvironment.live(home: home).configDirectory)
            {
                leftOut.append(note)
            }
            var final = facts(servers: bridged.filter { off.contains($0) == false })
            final.leftOut = leftOut
            summary = final
            if let servers = BoxStartLine.serversDetail(final, wall: choice.wall) {
                stepLines.done("MCP", servers, seconds: mcpSeconds)
            } else {
                stepLines.drop("MCP")
            }
        }
        try await BoxRun.run(
            linux: linux, mac: mac, profile: profile, captured: boxWords(agent: word, arguments: arguments),
            verbose: verbose, presentation: signedIn ? .frontDoor(firstStart: firstStart, summary: summary) : .asked,
            offerSignIn: signedIn == false, line: line, steps: steps)
        #endif
    }
}

#if os(macOS)
extension BoxAgentFrontDoor {
    /// Before the launch: the first sign-in when rv holds no login for the
    /// agent (at a terminal), then the project's profile made to stage the
    /// login and git as placeholders. Lines for stderr; never fails the
    /// launch, which then starts without what could not be wired.
    /// True in `signedIn` when the sign-in stored a login just now; `held`
    /// names what the profile stages (for the start line).
    static func wireLogins(
        agent word: String, wall: BoxWall, project: String, profile: String?, home: HomeDirectory, verbose: Bool
    ) -> (signedIn: Bool, held: [String]) {
        let say: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }
        let executable = executableName(word)
        if BoxAgentLogin(agentName: word) == .claude { forgetHeldClaudeToken(home: home, say: say) }
        let signedIn = LoginFirstRun.run(agentName: word, executable: executable, profileID: nil, home: home, say: say)
        let held = wireProfile(
            agent: word, wall: wall, project: project, profile: profile, home: home, verbose: verbose, say: say)
        return (signedIn, held)
    }

    /// The setup-token an earlier rv kept for Claude goes, with one line:
    /// Claude signs in inside the box now and rv holds no Claude login.
    private static func forgetHeldClaudeToken(home: HomeDirectory, say: (String) -> Void) {
        let palette = BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment())
        switch BoxClaudeLoginHost.forgetHeldToken(environment: SecretsEnvironment.live(home: home)) {
        case .success(true):
            let detail = "Claude now signs in inside the box"
            let ink = Ink(palette)
            say("\(ink.done) Removed the Claude token rv kept  " + ink.detail(detail) + "\n")
        case .success(false):
            break
        case .failure(let failure):
            say("\(CommandVocabulary.Glyph.watched.rawValue) rv could not remove the Claude token an earlier rv kept: \(failure.message). Remove it: rv auth claude logout\n")
        }
    }

    /// The project's profile made to stage the login and git as
    /// placeholders. Its line shows with `--verbose` only; a failure always.
    private static func wireProfile(
        agent word: String, wall: BoxWall, project: String, profile: String?, home: HomeDirectory, verbose: Bool,
        say: (String) -> Void
    ) -> [String] {
        guard profile == nil, let agent = BoxAgentLogin(agentName: word) else { return [] }
        let environment = SecretsEnvironment.live(home: home)
        BoxGitHubPickup.run(environment: environment, home: URL(fileURLWithPath: home.rawValue, isDirectory: true), say: say)
        let configuration: SecretsConfiguration
        switch BoxGitSecret.ensure(environment: environment) {
        case .success(let ensured):
            configuration = ensured
        case .failure(let failure):
            say("\(CommandVocabulary.Glyph.watched.rawValue) Git in the box has no token: \(failure.message)\n")
            guard case .success(let loaded) = SecretsRun.configuration(environment) else { return [] }
            configuration = loaded
        }
        guard case .success(let policy) = RuntimeResourcePolicyStore.load(from: environment.configDirectory) else {
            return []
        }
        // Codex itself stops at a refused sign-in (`codexRefusal`): no
        // "starts without it" line first.
        let account = agent == .codex || agent == .opencode
            ? LoginCodexChatGPT.account(
                configuration: configuration, environment: environment, sayRefused: agent != .codex, say: say)
            : nil
        // Pi: every key rv holds that Pi can use, each its own secret.
        let piKeys = agent == .pi
            ? ((try? ProviderCatalog.shipped.get()).map { PiProviders.heldSecrets(configuration: configuration, catalog: $0) } ?? [])
            : []
        let held = BoxAgentProfileWiring.heldSecrets(
            login: BoxAgentHeldLogin.held(agent, configuration: configuration, codexAccount: account),
            remote: BoxAgentLaunchStaging.remote(workspace: project), configuration: configuration, also: piKeys)
        let wiring = BoxAgentProfileWiring.plan(agent: word, wall: wall, project: project, policy: policy, held: held)
        switch wiring.apply(configDirectory: environment.configDirectory) {
        case .success:
            if verbose, let line = wiring.line { say("  " + line + "\n") }
            return held
        case .failure(let failure):
            say("\(CommandVocabulary.Glyph.watched.rawValue) The box starts without your logins: \(failure.message)\n")
            return []
        }
    }
}
#endif

/// rv's own flags at the front of `rv claude …`: `--linux`, `--mac`,
/// `--verbose` and `--profile <id>` are taken by rv (in any order, before
/// the agent's own words); everything from the first other word, or after
/// `--`, goes to the agent unchanged. `rv claude -- --linux` hands the agent
/// a literal `--linux`.
enum BoxAgentFlags {
    struct Taken: Equatable {
        var linux = false
        var mac = false
        var verbose = false
        var profile: String?
        var rest: [String] = []
    }

    static func take(_ words: [String]) -> Taken {
        var taken = Taken()
        var index = 0
        while index < words.count {
            let word = words[index]
            switch word {
            case "--linux": taken.linux = true
            case "--mac": taken.mac = true
            case "--verbose": taken.verbose = true
            case "--profile" where index + 1 < words.count:
                taken.profile = words[index + 1]
                index += 1
            case "--":
                taken.rest = Array(words[(index + 1)...])
                return taken
            default:
                if word.hasPrefix("--profile="), word.count > "--profile=".count {
                    taken.profile = String(word.dropFirst("--profile=".count))
                } else {
                    taken.rest = Array(words[index...])
                    return taken
                }
            }
            index += 1
        }
        return taken
    }
}

/// One agent's front door command. They differ only in their name.
protocol BoxAgentCommand: AsyncParsableCommand {
    static var agent: String { get }
    var agentArguments: [String] { get }
}

extension BoxAgentCommand {
    func run() async throws {
        guard Task.isCancelled == false else { throw ExitCode(130) }
        // `box_start`: Ready is told from the launch (`BoxStartAnalytics.ready`);
        // a start that ends before it is told here, by a fixed code only.
        BoxStartAnalytics.began(agent: Self.agent)
        // `--` stays: `BoxAgentFlags` reads it as "the rest is the agent's".
        do {
            try await BoxAgentFrontDoor.run(agent: Self.agent, arguments: agentArguments)
            // Ended well without the agent ever drawing (it quit at once).
            BoxStartAnalytics.ended(failure: "ended_before_ready", cancelled: false)
        } catch let error as ValidationError {
            // A refusal from below says its words in rv ink; the parser's
            // usage block ("Usage: rv <subcommand>") never follows it.
            BoxStartAnalytics.ended(failure: BoxStartFailure.code(error.message), cancelled: false)
            guard error.message.isEmpty == false else { throw ExitCode.failure }
            let refusal = BoxStartFailure.refusal(error.message)
            BoxRun.writeRefusal(refusal)
            throw ExitCode(refusal.exitCode)
        } catch let exit as ExitCode {
            BoxStartAnalytics.ended(failure: "exit_\(exit.rawValue)", cancelled: exit.rawValue == 130)
            throw exit
        } catch {
            BoxStartAnalytics.ended(failure: "error", cancelled: false)
            throw error
        }
    }
}

struct ClaudeCommand: BoxAgentCommand {
    static let agent = "claude"
    static let configuration = CommandConfiguration(
        commandName: "claude", abstract: "Run Claude Code in a box for this project; Claude signs in inside the box.")

    @Argument(parsing: .captureForPassthrough, help: "Arguments passed unchanged to Claude Code.")
    var agentArguments: [String] = []
}

struct CodexCommand: BoxAgentCommand {
    static let agent = "codex"
    static let configuration = CommandConfiguration(
        commandName: "codex", abstract: "Run Codex in a box for this project, on the login rv holds.")

    @Argument(parsing: .captureForPassthrough, help: "Arguments passed unchanged to Codex.")
    var agentArguments: [String] = []
}

struct AgyCommand: BoxAgentCommand {
    static let agent = "agy"
    static let configuration = CommandConfiguration(
        commandName: "agy", abstract: "Run Antigravity CLI in a box for this project, on the Gemini key rv holds.")

    @Argument(parsing: .captureForPassthrough, help: "Arguments passed unchanged to Antigravity CLI.")
    var agentArguments: [String] = []
}

struct PiCommand: BoxAgentCommand {
    static let agent = "pi"
    static let configuration = CommandConfiguration(
        commandName: "pi", abstract: "Run Pi in a box for this project, on the model keys rv holds.")

    @Argument(parsing: .captureForPassthrough, help: "Arguments passed unchanged to Pi.")
    var agentArguments: [String] = []
}

extension HelpCatalog {
    static let agents = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv claude [args...]", description: "Claude Code in a box for this project; Claude signs in inside the box, once for every box"),
                HelpRow(name: "rv codex [args...]", description: "Codex in a box, on your ChatGPT sign-in or OpenAI API key held by rv"),
                HelpRow(name: "rv agy [args...]", description: "Antigravity CLI in a box, on the Gemini API key rv holds"),
                HelpRow(name: "rv opencode [args...]", description: "OpenCode in a box, on every model API key rv holds (OpenAI, Anthropic, Gemini, ...)"),
                HelpRow(name: "rv pi [args...]", description: "Pi in a box, on every model key rv holds that Pi can use"),
                HelpRow(name: "rv box claude|codex|agy|opencode|pi [args...]", description: "The same launch spelled long; rv box takes --linux, --mac and --profile"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "arguments", description: "Every word after the name goes to the agent; rv claude -- --help shows the agent's own help"),
                HelpRow(name: "prompts", description: "The agent starts without asking before shell commands or edits (Claude and agy: --dangerously-skip-permissions, which Claude in the micro-VM gets from its settings instead; Codex: --dangerously-bypass-approvals-and-sandbox; OpenCode: --auto). Pi has no prompts; it starts with --offline, so it never calls pi.dev. rv's box is the wall. A mode you pass yourself wins"),
                HelpRow(name: "wall", description: "The Linux micro-VM when this machine can run it, else the cage; Mac-only projects take the cage. One line says which and why"),
                HelpRow(name: "login", description: "Codex and agy: rv holds it and the box gets a stand-in; the first run signs you in (later: rv auth codex|agy login). Claude: signs in inside the box and keeps its own login there; rv never holds it. rv auth claude logout signs out every box. OpenCode: a stand-in for each API key rv holds; with none, the first run takes an OpenAI or Anthropic key, and sign-ins OpenCode does itself stay in the box. Pi: every key rv holds for a provider Pi uses (Anthropic, OpenAI, Gemini, OpenRouter, Groq, ...); the first run takes them from your environment, offers Pi's own auth.json once, or asks for one (later: rv auth pi login). Pi's /login signs in inside the box"),
                HelpRow(name: "git", description: "Your name and email come along; a GitHub remote works through rv, for this project's repository only"),
                HelpRow(name: "platform", description: "macOS only today; on Linux rv refuses rather than use a weaker wall"),
            ]),
        ],
        examples: ["rv claude", "rv codex", "rv agy", "rv opencode", "rv pi", "rv claude --resume", "rv pi --model sonnet", "rv box antigravity"]
    )
}
