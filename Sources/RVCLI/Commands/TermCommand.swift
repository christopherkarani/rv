#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Dispatch
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVService
import RVTerm
import RVTheme
import Synchronization

/// `rv term`: the full-screen view of what rv is doing (v5c, "the cut").
///
/// It reads what rvd and the hook write (the audit log, the local decision
/// log and the guard mode) and never writes any of them. Glance and
/// Stream; keys 1 and 2, space, tab, f, esc, ? and q. rv asks nothing in
/// the free product (the plain stop, 18 Dec): a stop is a red line in
/// Stream with its card under it, and there is no allow or deny key.
struct Term: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "term",
        abstract: "Watch what rv is doing, full screen."
    )

    @Option(name: .long, help: "Open on glance or stream.")
    var view: String?

    @Argument(help: "A box run to open (its short id, like cc8a1), or box for the newest running one.")
    var run: String?

    @Flag(name: .long, help: "Print one frame and exit (also what a pipe gets).")
    var once = false

    func run() async throws {
        var start = TermView.glance
        if let view {
            guard let named = TermView(deepLinkName: view) else {
                throw CLIUsageError("No view named \(view).", examples: ["rv term --view glance", "rv term --view stream"])
            }
            start = named
        }
        guard let home = CLIProcess.home() else {
            throw ValidationError("HOME is not set, so there is no rv folder to read.")
        }
        var sources = TermSources(home: home)
        var state = TermState(now: Date(), mode: sources.mode(), start: start)
        state.pausedUntil = sources.pausedUntil()
        state.closedRuns = sources.closedRuns()
        // v5b's Watched lives on as Stream's would-stop filter.
        if view?.lowercased() == "watched" { state.stopsOnly = true }
        state.hostName = Self.hostName()
        state.folder = FileManager.default.currentDirectoryPath
        let interactive = !once && isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        // On a terminal the first frame does not wait for the boxes: their
        // helpers can take seconds each, and the loop asks them right after
        // it draws. A printed frame (and a run page opened by id) asks first.
        sources.refresh(&state, askBoxes: !interactive || run != nil)
        if let run {
            let id = run.lowercased() == "box" ? (state.runs.first(where: \.isRunning) ?? state.runs.first)?.id : run
            guard let id, state.open(run: id) else {
                throw ValidationError("No box run \(run). Running ones show on Glance.")
            }
        }
        let depth = ColorDepth(environment: CLIProcess.environment(), stdoutIsTTY: isatty(STDOUT_FILENO) == 1)
        let palette = TermPaint.Palette(
            depth: depth,
            background: depth == .none
                ? .dark : ThemeProbeFactory.live(jsonFlag: false, robotFlag: false, plainFlag: false, noColorFlag: false).background)
        state.canAnswer = Self.canAnswer(
            interactive: interactive, ownerTerminal: LoosenRoute.isOwnerTerminal(), environment: CLIProcess.environment())
        guard interactive else {
            // A pipe or an agent asked for rv term: the status lines, not
            // screen frames (the one look). `--once` still prints a frame.
            if once == false, isatty(STDOUT_FILENO) != 1, run == nil {
                await BareStatus.run()
                return
            }
            let size = TermTerminal.size() ?? (columns: 80, rows: 24)
            let frame = TermScreen.render(state, width: size.columns, height: size.rows)
            FileHandle.standardOutput.write(Data(TermPaint.frame(frame, palette: palette, raw: false).utf8))
            return
        }
        try await TermLoop.run(state: state, sources: sources, palette: palette)
    }

    /// This Mac's short name, for the breadcrumb.
    static func hostName() -> String? {
        let name = ProcessInfo.processInfo.hostName
        let short = name.split(separator: ".").first.map(String.init) ?? name
        return short.isEmpty || short == "localhost" ? nil : short
    }

    /// Whether `h`, `e`, `n` and the box keys may run their rv command
    /// here: a person at the owner's terminal (stdin and stdout, not CI),
    /// and no agent's marker in the environment. An agent holding a
    /// pseudo-terminal (`script`, `expect`) gets the command to type instead.
    static func canAnswer(interactive: Bool, ownerTerminal: Bool, environment: [String: String]) -> Bool {
        interactive && ownerTerminal && AgentHostMarkers.underAnAgent(in: environment) == false
    }
}

/// Where rv term's numbers come from, and how far it has read each.
struct TermSources: Sendable {
    let home: HomeDirectory
    let configDirectory: URL
    private var auditCursor = AuditCursor()
    private var decisionCursor: DecisionLogCursor?
    private var sawDecisionLog = false
    private var steps: TermStepsReader

    init(home: HomeDirectory) {
        self.home = home
        self.configDirectory = RVPolicyPaths.configDirectory(home: home)
        steps = TermStepsReader(home: home.path, configDirectory: configDirectory)
    }

    /// Runs closed with `x`, one runtime id a line, newest last.
    var closedRunsFile: URL { configDirectory.appendingPathComponent("term-closed-runs") }

    func closedRuns() -> Set<String> {
        guard let text = try? String(contentsOf: closedRunsFile, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map { String($0).lowercased() }.filter { !$0.isEmpty && $0.count <= 64 })
    }

    /// Keeps the newest 200; a failed write only means they show again
    /// next launch.
    func saveClosedRuns(_ runs: Set<String>) {
        let lines = runs.sorted().suffix(200).joined(separator: "\n") + "\n"
        try? Data(lines.utf8).write(to: closedRunsFile, options: .atomic)
    }

    /// Watching while paused or observing, else guarding.
    func mode(now: Date = Date()) -> TermMode {
        let config = GuardConfig.read(home: home)
        // Observe set for the machine or for any agent (`rv setup --observe`
        // sets it per host): the header must not say rv is guarding.
        let observing = config.machineMode == .observe || config.hosts.values.contains(.observe) || observesAll()
        return config.activePause(at: now) != nil || observing ? .watching : .guarding
    }

    /// `rv observe on` writes `guard.observe = "all"`. Read here as well as
    /// through GuardConfig, so the header is right on every build.
    func observesAll() -> Bool {
        struct File: Decodable {
            struct Guard: Decodable { var observe: String? }
            var `guard`: Guard?
        }
        let url = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: url), data.count < 1 << 20,
              let file = try? JSONDecoder().decode(File.self, from: data)
        else { return false }
        return file.guard?.observe == "all"
    }

    /// When the owner's `rv pause` ends, while one is open.
    func pausedUntil(now: Date = Date()) -> Date? {
        GuardConfig.read(home: home).activePause(at: now)?.until
    }

    /// Reads whatever is new since the last call into `state`. `now` is
    /// the clock "today" and the week window are counted from.
    mutating func refresh(_ state: inout TermState, now: Date = Date(), askBoxes: Bool = false) {
        state.mode = mode(now: now)
        state.pausedUntil = pausedUntil(now: now)
        let ledger = AuditLedger(configDirectory: configDirectory)
        var audit: [AuditEvent] = []
        while true {
            let (events, next) = ledger.events(after: auditCursor, limit: 5_000)
            auditCursor = next
            audit += events.filter { $0.time >= now.addingTimeInterval(-TermTally.weekWindow) }
            if events.isEmpty { break }
        }
        let log = DecisionLog(configDirectory: configDirectory)
        let read = log.read(after: decisionCursor, now: now)
        decisionCursor = read.cursor
        if !read.records.isEmpty || FileManager.default.fileExists(atPath: log.directory.path) {
            sawDecisionLog = true
        }
        // Decisions first, so a would-stop can mark the command it explains.
        if sawDecisionLog {
            state.absorb(decisions: read.records.filter { $0.time >= now.addingTimeInterval(-TermTally.weekWindow) }, now: now)
        }
        state.absorb(audit: audit, now: now)
        steps.refresh(&state)
        state.describeStops(TermStopCards.card)
        // The interactive loop asks boxes itself, off its thread.
        if askBoxes { TermBox.refresh(&state) }
    }
}

/// The interactive loop: raw keys in, a full frame out on every key, tick
/// and resize.
enum TermLoop {
    enum Input: Sendable {
        /// A key, and the reader's generation when it was read.
        case key(TermKey, generation: UInt64)
        case tick
        /// A spinner frame: redraw only, read nothing.
        case frame
        /// What the boxes answered, asked off this loop.
        case boxes([TermBox.Answer])
        case resize
    }

    /// How often a spinner moves while something on screen is working.
    static let frameMilliseconds = 100

    static func run(state initial: TermState, sources initialSources: TermSources, palette: TermPaint.Palette) async throws {
        guard TermTerminal.engage() else {
            throw ValidationError("Could not take over this terminal.")
        }
        defer { TermTerminal.restore() }
        var sources = initialSources
        let (inputs, continuation) = AsyncStream.makeStream(of: Input.self)
        TermTerminal.readKeys { continuation.yield(.key($0, generation: $1)) }
        let resize = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
        signal(SIGWINCH, SIG_IGN)
        resize.setEventHandler { continuation.yield(.resize) }
        resize.resume()
        var stops: [any DispatchSourceSignal] = [resize]
        for number in [SIGTERM, SIGHUP, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                // Ctrl-C while an agent has the terminal is the agent's.
                if number == SIGINT, TermTerminal.handingOver.withLock({ $0 }) { return }
                TermTerminal.restore()
                exit(0)
            }
            source.resume()
            stops.append(source)
        }
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                continuation.yield(.tick)
            }
        }
        let frames = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Self.frameMilliseconds))
                continuation.yield(.frame)
            }
        }
        var asking: Task<Void, Never>?
        var askedBoxes = Date.distantPast
        /// Boxes are asked off this loop: their helpers can take seconds,
        /// and the screen and keys must not wait on them.
        func askBoxes(_ state: TermState) {
            guard asking == nil else { return }
            let targets = TermBox.targets(state)
            guard !targets.isEmpty else { return }
            askedBoxes = Date()
            asking = Task.detached { continuation.yield(.boxes(TermBox.ask(targets))) }
        }
        defer {
            ticker.cancel()
            frames.cancel()
            asking?.cancel()
            stops.forEach { $0.cancel() }
        }
        var state = initial
        draw(state, palette: palette)
        askBoxes(state)
        for await input in inputs {
            switch input {
            case .tick:
                sources.refresh(&state)
                // Every few seconds while an agent works; boxes where every
                // agent waits (or rests) are asked far less, so rv term does
                // not keep their VMs busy.
                let busy = state.runs.contains { run in
                    run.isRunning && (run.status == .working || run.status == .running
                        || run.steps.last.map { Date().timeIntervalSince($0.time) < 30 } == true)
                }
                let every = busy ? TermBox.askEvery : TermBox.askQuiet
                if Date().timeIntervalSince(askedBoxes) >= every { askBoxes(state) }
            case .frame:
                guard state.animating else { continue }
                state.tick(Date())
            case .boxes(let answers):
                asking = nil
                TermBox.apply(answers, to: &state)
            case .resize:
                break
            case .key(.exit, _):
                return
            case .key(_, let generation) where TermTerminal.typedAhead(generation):
                // Typed while a command had the terminal: never replayed.
                continue
            case .key(.other, _):
                continue
            case .key(.input(let key), _):
                let width = TermTerminal.size()?.columns ?? 80
                let closed = state.closedRuns
                guard state.press(key, width: width) else { return }
                if state.closedRuns != closed { sources.saveClosedRuns(state.closedRuns) }
                if let home = state.takeHome() {
                    let outcome = await bringHome(home)
                    state.finishHome(ok: outcome.ok, line: outcome.line)
                    sources.refresh(&state)
                }
                if let enter = state.takeEnter() {
                    let outcome = await enterAgent(enter)
                    state.finishEnter(ok: outcome.ok, line: outcome.line)
                    sources.refresh(&state, askBoxes: true)
                }
                // A box answer can ask for the next one (a file list, then
                // the first file's diff): each is drawn for before it runs.
                while let call = state.takeBoxCall() {
                    draw(state, palette: palette)
                    TermBoxCalls.perform(call, on: &state)
                    switch call {
                    case .restore, .rewind, .redo: sources.refresh(&state, askBoxes: true)
                    default: break
                    }
                }
                if let undo = state.takeUndo() {
                    draw(state, palette: palette)
                    let outcome = TermBox.undo(undo)
                    state.finishUndo(ok: outcome.ok, line: outcome.line)
                    sources.refresh(&state, askBoxes: true)
                }
            }
            draw(state, palette: palette)
        }
    }

    /// Runs `rv box done` in a finished run's folder on the normal
    /// screen, where its review asks keep or drop, then takes the screen
    /// back.
    static func bringHome(_ request: TermHomeRequest) async -> (ok: Bool, line: String) {
        await TermTerminal.pauseKeys()
        TermTerminal.restore()
        TermTerminal.write("\(CommandVocabulary.Glyph.rv.rawValue) rv term  cd \(request.project) && rv box done\n\n")
        let status = TermBox.boxDone(in: request.project)
        let ok = status == 0
        let line = ok ? "Run \(request.run) came home" : "Run \(request.run) did not come home; nothing changed here"
        if !ok {
            TermTerminal.write("\n\(CommandVocabulary.Glyph.stopped.rawValue) \(line)\n"
                + "\(CommandVocabulary.Glyph.next.rawValue) press return to go back to rv term\n")
            await TermTerminal.waitForReturn()
        }
        _ = TermTerminal.engage()
        TermTerminal.dropTypedAhead()
        TermTerminal.resumeKeys()
        return (ok, line)
    }

    /// Hands the terminal to `rv <agent> --continue` (or the agent's own
    /// words for it) in the run's folder, and takes the screen back when
    /// the agent exits.
    static func enterAgent(_ request: TermEnterRequest) async -> (ok: Bool, line: String) {
        await TermTerminal.pauseKeys()
        TermTerminal.restore()
        TermTerminal.write("\(CommandVocabulary.Glyph.rv.rawValue) rv term  \(request.command)\n\n")
        TermTerminal.handingOver.withLock { $0 = true }
        let status = TermBox.runAgent(request)
        TermTerminal.handingOver.withLock { $0 = false }
        let folder = (request.project as NSString).lastPathComponent
        let ok = status != nil
        let line = ok ? "Back from \(request.agent) in \(folder)" : "Could not start rv \(request.agent) in \(request.project)"
        if !ok {
            TermTerminal.write("\n\(CommandVocabulary.Glyph.stopped.rawValue) \(line)\n"
                + "\(CommandVocabulary.Glyph.next.rawValue) press return to go back to rv term\n")
            await TermTerminal.waitForReturn()
        }
        _ = TermTerminal.engage()
        TermTerminal.dropTypedAhead()
        TermTerminal.resumeKeys()
        return (ok, line)
    }

    static func draw(_ state: TermState, palette: TermPaint.Palette) {
        let size = TermTerminal.size() ?? (columns: 80, rows: 24)
        let frame = TermScreen.render(state, width: size.columns, height: size.rows)
        TermTerminal.write("\u{1B}[H" + TermPaint.frame(frame, palette: palette, raw: true))
    }
}

/// A key as rv term reads it.
enum TermKey: Equatable, Sendable {
    case input(TermInput)
    /// Ctrl-C, Ctrl-D, or the end of input: leave now, sheet or not.
    case exit
    case other

    /// Decodes one read's bytes. A lone ESC is Esc; `ESC [ A`...`D` are
    /// the arrows and `ESC [ Z` is Shift-Tab; other escape sequences
    /// (mouse, function keys) are ignored.
    static func decode(_ bytes: [UInt8]) -> [TermKey] {
        guard let first = bytes.first else { return [] }
        if first == 0x1B {
            switch bytes {
            case [0x1B]: return [.input(.navigation(.escape))]
            case [0x1B, 0x5B, 0x41], [0x1B, 0x4F, 0x41]: return [.input(.up)]
            case [0x1B, 0x5B, 0x42], [0x1B, 0x4F, 0x42]: return [.input(.down)]
            case [0x1B, 0x5B, 0x43], [0x1B, 0x4F, 0x43]: return [.input(.right)]
            case [0x1B, 0x5B, 0x44], [0x1B, 0x4F, 0x44]: return [.input(.left)]
            case [0x1B, 0x5B, 0x5A]: return [.input(.navigation(.backTab))]
            default: return [.other]
            }
        }
        // Printable keys stay characters: TermState says what each means
        // (`TermInput.command(for:)`), so the ctrl-k palette can take text.
        return bytes.map { byte in
            switch byte {
            case UInt8(ascii: " "): return .input(.navigation(.space))
            case 0x09: return .input(.navigation(.tab))
            case 0x0D, 0x0A: return .input(.enter)
            case 0x0B: return .input(.palette)
            case 0x08, 0x7F: return .input(.backspace)
            case 0x03, 0x04: return .exit
            case 0x21...0x7E: return .input(.character(Character(Unicode.Scalar(byte))))
            default: return .other
            }
        }
    }
}

/// Paints rendered lines as terminal text, in the v5c palette.
enum TermPaint {
    /// The colours for one terminal: its depth and whether it is light or
    /// dark.
    struct Palette: Equatable, Sendable {
        var depth: ColorDepth
        var background: TerminalBackground

        init(depth: ColorDepth, background: TerminalBackground = .dark) {
            self.depth = depth
            self.background = background
        }

        var light: Bool { background == .light }

        /// The mock's page background, which faded text mixes toward.
        var paper: RGB24 { RGB24(hex: light ? 0xFBFBFD : 0x0C0C0F) }

        /// The ink's colour, and the ANSI slot it falls back to at 16
        /// colours (nil: the terminal's own foreground).
        func ink(_ ink: TermInk) -> (rgb: RGB24, ansi16: UInt8?) {
            switch ink {
            case .fg: return (RGB24(hex: light ? 0x1B1B20 : 0xECECF1), nil)
            case .soft: return (RGB24(hex: light ? 0x44444E : 0xB9B9C3), nil)
            case .mute: return (RGB24(hex: light ? 0x6A6A75 : 0x85858F), 8)
            case .ghost: return (RGB24(hex: light ? 0xA2A2AC : 0x50505B), light ? 7 : 8)
            case .hair: return (RGB24(hex: light ? 0xD9D9E0 : 0x2B2B33), light ? 7 : 8)
            case .rv: return (RGB24(hex: light ? 0x5A43DC : 0xB8A9FF), light ? 5 : 13)
            case .stop: return (RGB24(hex: light ? 0xCF222E : 0xFF7A7A), light ? 1 : 9)
            case .watch: return (RGB24(hex: light ? 0x9A6100 : 0xFFCF6B), light ? 3 : 11)
            case .ok: return (RGB24(hex: light ? 0x0E7A50 : 0x6EE7B7), light ? 2 : 10)
            case .go: return (RGB24(hex: light ? 0x0A66C2 : 0x7CC4FF), light ? 4 : 12)
            case .agent: return (RGB24(hex: light ? 0xA3329C : 0xF0A6FF), light ? 6 : 14)
            case .back: return (RGB24(hex: light ? 0x4F5BD5 : 0x8EA2FF), light ? 4 : 12)
            }
        }

        func fill(_ fill: TermFill) -> RGB24 {
            switch fill {
            case .sel: return RGB24(hex: light ? 0xEBE8FF : 0x1F1D33)
            case .panel: return RGB24(hex: light ? 0xF2F2F6 : 0x131318)
            case .watch: return RGB24(hex: light ? 0xFCF1D8 : 0x362A10)
            case .ok: return RGB24(hex: light ? 0xDFF5EB : 0x0F2F24)
            case .stop: return RGB24(hex: light ? 0xFDE6E7 : 0x3D1619)
            }
        }

        /// The SGR parameters for one span, or none.
        func codes(_ span: TermSpan) -> [String] {
            // No colour (a pipe, NO_COLOR, TERM=dumb) means no escapes at all.
            guard depth != .none else { return [] }
            var codes: [String] = []
            if span.bold { codes.append("1") }
            switch depth {
            case .none:
                break
            case .ansi16:
                let ink = self.ink(span.ink)
                if span.faded {
                    codes.append("2")
                }
                switch span.fill {
                case nil, .panel?:
                    if let slot = ink.ansi16 { codes.append(Self.foreground16(slot)) }
                case .sel?:
                    codes.append("7")
                case .watch?, .ok?, .stop?:
                    if let slot = ink.ansi16 { codes.append(Self.foreground16(slot)) }
                    codes.append("7")
                }
            case .ansi256, .truecolor:
                var color = ink(span.ink).rgb
                var back = span.fill.map(fill)
                if span.faded {
                    color = Self.mix(color, paper, 0.62)
                    back = back.map { Self.mix($0, paper, 0.62) }
                }
                if let code = TerminalInk(rgb: color, ansi16: 7).foreground(depth) { codes.append(code) }
                if let back, let code = TerminalInk(rgb: back, ansi16: 0).background(depth) { codes.append(code) }
            }
            return codes
        }

        static func foreground16(_ slot: UInt8) -> String {
            slot < 8 ? "\(30 + Int(slot))" : "\(90 + Int(slot) - 8)"
        }

        static func mix(_ a: RGB24, _ b: RGB24, _ t: Double) -> RGB24 {
            func channel(_ x: UInt8, _ y: UInt8) -> UInt8 {
                UInt8(max(0, min(255, (Double(x) + (Double(y) - Double(x)) * t).rounded())))
            }
            return RGB24(red: channel(a.red, b.red), green: channel(a.green, b.green), blue: channel(a.blue, b.blue))
        }
    }

    /// The whole frame. `raw` ends lines with CR LF and clears each line's
    /// tail (the terminal is in raw mode and the old frame is underneath).
    static func frame(_ lines: [TermLine], palette: Palette, raw: Bool) -> String {
        var out = ""
        for (index, line) in lines.enumerated() {
            for span in line {
                let codes = palette.codes(span)
                if codes.isEmpty {
                    out += span.text
                } else {
                    out += "\u{1B}[\(codes.joined(separator: ";"))m\(span.text)\u{1B}[0m"
                }
            }
            if raw {
                out += "\u{1B}[K"
                if index < lines.count - 1 { out += "\r\n" }
            } else {
                out += "\n"
            }
        }
        return out
    }
}

/// The terminal rv term takes over: raw mode, the alternate screen, no
/// cursor, and all of it put back on the way out (`restore` is safe to
/// call more than once, from a signal handler's queue too).
enum TermTerminal {
    private struct Saved: @unchecked Sendable {
        var termios: termios
    }

    private static let saved = Mutex<Saved?>(nil)

    static func engage() -> Bool {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return false }
        var raw = original
        cfmakeraw(&raw)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return false }
        saved.withLock { $0 = Saved(termios: original) }
        write("\u{1B}[?1049h\u{1B}[?25l\u{1B}[2J")
        return true
    }

    static func restore() {
        guard var taken = saved.withLock({ value -> Saved? in
            defer { value = nil }
            return value
        }) else { return }
        write("\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l")
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &taken.termios)
    }

    static func size() -> (columns: Int, rows: Int)? {
        var window = winsize()
        guard ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &window) == 0, window.ws_col > 0, window.ws_row > 0 else {
            return nil
        }
        return (Int(window.ws_col), Int(window.ws_row))
    }

    static func write(_ text: String) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return Foundation.write(STDOUT_FILENO, base + offset, buffer.count - offset)
            }
            if written <= 0 {
                if written < 0, errno == EINTR { continue }
                return
            }
            offset += written
        }
    }

    private static let reader = Mutex(TermKeyReader())
    /// An agent has the terminal (`e`): its Ctrl-C must not end rv term.
    static let handingOver = Mutex(false)

    /// Reads stdin on its own thread, so a blocking read never holds a
    /// Swift concurrency thread. It polls, so `pauseKeys` can park it while
    /// a command reads the same terminal (a password prompt).
    static func readKeys(_ deliver: @escaping @Sendable (TermKey, UInt64) -> Void) {
        let thread = Thread {
            var buffer = [UInt8](repeating: 0, count: 64)
            while true {
                let paused = reader.withLock { $0.parkIfPaused() }
                if paused {
                    usleep(20_000)
                    continue
                }
                var ready = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let polled = poll(&ready, 1, 50)
                if polled < 0, errno == EINTR { continue }
                if polled == 0 || reader.withLock({ $0.paused }) { continue }
                let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else {
                    let generation = reader.withLock { $0.finish() }
                    deliver(.exit, generation)
                    return
                }
                let generation = reader.withLock { $0.generation }
                for key in TermKey.decode(Array(buffer[0..<count])) { deliver(key, generation) }
            }
        }
        thread.start()
    }

    /// Stops reading keys and returns once the reader is parked, or at
    /// once when it has already stopped (end of input).
    static func pauseKeys() async {
        reader.withLock { $0.pause() }
        while !reader.withLock({ $0.isStill }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Throws away what was typed ahead: bytes still in the terminal's
    /// input queue, and keys already read but not yet handled.
    static func dropTypedAhead() {
        _ = tcflush(STDIN_FILENO, TCIFLUSH)
        reader.withLock { $0.dropTypedAhead() }
    }

    /// Whether a key read under `generation` was typed ahead of the last
    /// `dropTypedAhead`.
    static func typedAhead(_ generation: UInt64) -> Bool {
        reader.withLock { $0.isTypedAhead(generation) }
    }

    static func resumeKeys() {
        reader.withLock { $0.resume() }
    }

    /// Waits for a line on stdin (the terminal is back in its normal mode).
    static func waitForReturn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Thread {
                _ = readLine()
                done.resume()
            }.start()
        }
    }
}

/// What rv term's key reader and its loop share: whether the reader is
/// paused (a command has the terminal), whether it has parked or stopped,
/// and the generation that marks keys typed ahead of an answer.
struct TermKeyReader: Equatable, Sendable {
    private(set) var paused = false
    private(set) var parked = false
    /// The reader saw the end of input or an error and has stopped.
    private(set) var finished = false
    /// Bumped by `dropTypedAhead`: keys read under an older one are dropped.
    private(set) var generation: UInt64 = 0

    /// Asks the reader to stop reading.
    mutating func pause() {
        paused = true
        parked = false
    }

    /// The reader's side: parks when asked to. True while paused.
    mutating func parkIfPaused() -> Bool {
        if paused { parked = true }
        return paused
    }

    /// The reader stopped for good; returns the generation its last key
    /// (the exit) carries.
    mutating func finish() -> UInt64 {
        finished = true
        return generation
    }

    /// No key is being read: parked, or stopped for good. A reader that
    /// already stopped never parks, so waiting for `parked` alone would
    /// never end.
    var isStill: Bool { parked || finished }

    mutating func dropTypedAhead() { generation &+= 1 }

    func isTypedAhead(_ keyGeneration: UInt64) -> Bool { keyGeneration != generation }

    mutating func resume() {
        paused = false
        parked = false
    }
}
