#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVPolicy
import RVTheme

/// The motion Chris approved with the install mockup
/// (https://claude.ai/artifact/4URVJWeNSjXL2vKwvZeBgD): a spinner turns into
/// a ✓ that pops in, plain lines arrive one after another, and the verdict
/// line gets one faint green shimmer. Every step stays on screen at least
/// `minimumStep`, so a fast step still reads as a step and never flashes
/// past. Timings are the mockup's own numbers.
enum InkMotion {
    /// Spinner frame interval (`Ink.spinnerFrames`).
    static let frameNs: UInt64 = 80_000_000
    /// The least time a step's spinner is on screen before its ✓.
    static let minimumStepNs: UInt64 = 450_000_000
    /// Pause after a ✓ line before the next step starts.
    static let afterDoneNs: UInt64 = 140_000_000
    /// Pause after a plain line; a blank line is quicker.
    static let lineNs: UInt64 = 110_000_000
    static let blankLineNs: UInt64 = 60_000_000
    /// The doctor mockup's pace: one report line every 60 ms.
    static let reportLineNs: UInt64 = 60_000_000
    /// Pause between rows of a list (`rv protect`).
    static let rowNs: UInt64 = 30_000_000
    /// The ✓ shows dim this long, then green: the pop.
    static let popNs: UInt64 = 70_000_000
    /// One shimmer pass across the verdict line.
    static let shimmerNs: UInt64 = 1_100_000_000
    static let shimmerFrameNs: UInt64 = 35_000_000
    /// Characters lit at once by the shimmer.
    static let shimmerWidth = 4
    /// xterm-256 light green (#afffaf), the mockup's #b9f5d0.
    static let shimmerInk = "\u{1B}[38;5;157m"
    /// xterm-256 light blue (#afd7ff): the download bar's sweep, the
    /// box mockup's #b9dcff.
    static let barShimmerInk = "\u{1B}[38;5;153m"

    /// Motion only for a person at a terminal: never in a pipe, under an
    /// agent, in CI, or when they asked for none (`RV_NO_MOTION=1`).
    static func allowed(environment: [String: String], isTerminal: Bool) -> Bool {
        guard isTerminal else { return false }
        if environment["RV_NO_MOTION"].map({ $0.isEmpty == false && $0 != "0" }) == true { return false }
        if environment["CI"].map({ $0.isEmpty == false && $0 != "false" }) == true { return false }
        if (environment["TERM"] ?? "").lowercased() == "dumb" { return false }
        if AgentHostMarkers.underAnAgent(in: environment) { return false }
        return true
    }
}

/// Monotonic time and sleep, injectable so tests run with no waiting.
protocol InkClock: Sendable {
    func nowNs() -> UInt64
    func sleep(ns: UInt64)
}

struct LiveInkClock: InkClock {
    func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    func sleep(ns: UInt64) {
        guard ns > 0 else { return }
        Thread.sleep(forTimeInterval: Double(ns) / 1_000_000_000)
    }
}

/// How a step ended. The line is the words after the glyph.
enum InkStepEnd: Equatable, Sendable {
    /// `✓ words [0.4s]`.
    case done(String, detail: String? = nil)
    /// `◐ words`: done, but something needs the person.
    case watched(String)
    /// `✕ words`.
    case stopped(String)
    /// A line with no glyph of its own (a section heading the step found).
    case plain(String)
    /// The step printed nothing worth keeping (the spinner just goes away).
    case none
}

/// Paints rv ink steps: `⠋ Starting rvd…` while the work runs, then
/// `✓ rvd is answering [1.2s]` in its place. One writer; with motion off
/// it prints only the finished lines, so a pipe, a log or an agent sees the
/// same words with no escapes and no waiting.
struct InkSteps {
    let ink: Ink
    let animate: Bool
    private let clock: any InkClock
    private let sink: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "rv.ink.steps")
    /// Finished lines, escapes and all, for `--json`-less callers and tests.
    private(set) var transcript = ""
    /// The step `begin` started and `finish` has not ended.
    private var open: OpenStep?
    /// The terminal's width, to count wrapped rows when a group folds
    /// (0: assume no line wraps).
    var columns = 0
    /// The terminal's height: a line further up than this has scrolled
    /// away and is never rewritten (0: unknown, rewrite anyway).
    var screenRows = 0
    /// Tab and Dock progress, title and notifications (all off by default).
    var powers = TerminalPowers.none
    /// Spaces before every step, detail and verdict line (the install and
    /// uninstall pages indent their steps two). Plain `line`s are the
    /// caller's own and get none.
    var margin = ""
    /// The open group: where its lines start, its steps, and when it began.
    private var group: OpenGroup?

    private struct OpenGroup {
        var transcriptStart: String.Index
        var total: Int
        var finished = 0
        var started: UInt64
        /// Rows above this writer's own lines that fold too (a step
        /// install.sh painted before rv took the screen).
        var extraRows = 0
    }

    private struct OpenStep {
        var started: UInt64
        var spinner: DispatchSourceTimer?
        /// A grey line stands under the spinner's.
        var hasUnder = false
    }

    init(palette: Palette, animate: Bool, clock: any InkClock = LiveInkClock(), write: @escaping @Sendable (String) -> Void) {
        ink = Ink(palette)
        self.animate = animate
        self.clock = clock
        sink = write
    }

    /// Steps for this process's stdout: motion only when stdout is a
    /// terminal and `InkMotion.allowed` says so.
    static func stdout(palette: Palette, environment: [String: String] = ProcessInfo.processInfo.environment) -> InkSteps {
        let tty = isatty(STDOUT_FILENO) == 1
        var steps = InkSteps(
            palette: palette,
            animate: InkMotion.allowed(environment: environment, isTerminal: tty),
            write: { chunk in
                FileHandle.standardOutput.write(Data(chunk.utf8))
            })
        steps.columns = terminalColumns(isTerminal: tty)
        steps.screenRows = terminalRows(isTerminal: tty)
        steps.powers = TerminalPowers(environment: environment, isTerminal: tty, quiet: steps.animate == false)
        return steps
    }

    /// The same for stderr, where a launch says its lines.
    static func stderr(palette: Palette, environment: [String: String]) -> InkSteps {
        let tty = isatty(STDERR_FILENO) == 1
        var steps = InkSteps(
            palette: palette, animate: InkMotion.allowed(environment: environment, isTerminal: tty),
            write: { FileHandle.standardError.write(Data($0.utf8)) })
        steps.columns = terminalColumns(isTerminal: tty)
        steps.screenRows = terminalRows(isTerminal: tty)
        return steps
    }

    // MARK: Lines

    /// A finished line, then the mockup's short pause.
    mutating func line(_ text: String = "") {
        line(text, pause: text.isEmpty ? InkMotion.blankLineNs : InkMotion.lineNs)
    }

    /// A finished line, then `pause` (a mockup's own line pace).
    mutating func line(_ text: String, pause: UInt64) {
        emit(text + "\n")
        transcript += text + "\n"
        if animate { clock.sleep(ns: pause) }
    }

    /// A list row: like `line`, with the mockup's shorter 30 ms stagger.
    mutating func row(_ text: String) {
        emit(text + "\n")
        transcript += text + "\n"
        if animate { clock.sleep(ns: text.isEmpty ? InkMotion.blankLineNs : InkMotion.rowNs) }
    }

    /// A grey detail line under a step, indented two spaces.
    mutating func detail(_ text: String) {
        line(margin + "  " + ink.detail(text))
    }

    /// The verdict: `◆ rv is guarding this Mac [5.4s]`. With `shimmer` one
    /// faint green pass crosses it; the final paint is always `text`.
    mutating func verdict(_ text: String, shimmer: Bool = true) {
        let text = margin + text
        if animate, shimmer, ink.colorsEnabled {
            sweep(text)
        }
        emit((animate ? "\r\u{1B}[2K" : "") + text + "\n")
        transcript += text + "\n"
        if animate { clock.sleep(ns: InkMotion.lineNs) }
    }

    // MARK: Steps

    /// Runs `work` behind a spinner that stays at least `minimum`, then
    /// replaces it with the line `end` returns. The time in brackets is the
    /// work's own time, not the padding.
    @discardableResult
    mutating func step<T>(
        _ spinning: String,
        minimum: UInt64 = InkMotion.minimumStepNs,
        _ work: () throws -> T,
        end: (T, Double) -> InkStepEnd
    ) rethrows -> T {
        begin(spinning)
        let value: T
        do {
            value = try work()
        } catch {
            abandon()
            throw error
        }
        finish(minimum: minimum) { end(value, $0) }
        return value
    }

    /// A step with no result to read: `done` words and their time.
    mutating func step(_ spinning: String, done: String, _ work: () throws -> Void) rethrows {
        try step(spinning, work, end: { _, _ in .done(done) })
    }

    /// Starts a step whose work does not fit one closure (it spans calls).
    /// `finish` ends it; a second `begin` first ends the open one silently.
    mutating func begin(_ spinning: String) {
        if open != nil { abandon() }
        let started = clock.nowNs()
        open = OpenStep(started: started, spinner: animate ? startSpinner(spinning, began: started) : nil)
    }

    /// Starts a wait the person ends: `⠹ Copy the key there, or paste it
    /// here`, its words read again at every frame, and a grey line under it
    /// with the ways out. With motion off both lines are printed once.
    mutating func begin(live: @escaping @Sendable () -> String, under: String) {
        begin(live: live, under: [under])
    }

    /// The same with several grey lines under it.
    mutating func begin(live: @escaping @Sendable () -> String, under: [String]) {
        if open != nil { abandon() }
        let started = clock.nowNs()
        let below = under.map { $0.isEmpty ? "" : margin + "  " + ink.detail($0) }
        guard animate else {
            for text in ["\(margin)\(ink.hintMark) \(live())"] + below { line(text) }
            open = OpenStep(started: started, spinner: nil)
            return
        }
        emit("\n" + below.joined(separator: "\n") + "\u{1B}[\(below.count)A\r")
        let ink = self.ink
        open = OpenStep(
            started: started,
            spinner: startSpinner("", began: started) { frame in "\(ink.command(frame)) \(live())" }, hasUnder: true)
    }

    /// Ends the open step: the spinner stays until `minimum` has passed,
    /// then `end` (given the work's own seconds) paints the finished line.
    /// Without an open step it just paints the line.
    mutating func finish(minimum: UInt64 = InkMotion.minimumStepNs, _ end: (Double) -> InkStepEnd) {
        guard let current = open else {
            paint(end(0))
            return
        }
        open = nil
        let worked = clock.nowNs() &- current.started
        if animate, worked < minimum {
            clock.sleep(ns: minimum - worked)
        }
        if let spinner = current.spinner {
            spinner.cancel()
            queue.sync {}
            emit(current.hasUnder ? "\r\u{1B}[J" : "\r\u{1B}[2K")
        }
        paint(end(Double(worked) / 1_000_000_000))
    }

    /// Ends the open step with nothing on screen (the work threw).
    mutating func abandon() {
        guard let current = open else { return }
        open = nil
        if let spinner = current.spinner {
            spinner.cancel()
            queue.sync {}
            emit(current.hasUnder ? "\r\u{1B}[J" : "\r\u{1B}[2K")
        }
    }

    /// Starts a step whose spinner carries a bar that `progress` keeps
    /// current: `⠋ Getting box parts   ▇▇▇▇░░░░░░░░  38 of 115 MB`. With
    /// motion off nothing shows until `finish`.
    mutating func beginProgress(_ spinning: String, progress: @escaping @Sendable () -> (done: Int64, total: Int64)?) {
        beginProgress(spinning, column: 20, cells: 12, progress: progress) { done, total in
            "\(Self.megabytes(done)) of \(Self.megabytes(total)) MB"
        }
    }

    /// The same bar with its own column, width and words after it
    /// (`⠋ Rehearsing    ▇▇▇░░░░░░░  812 of 1,284 from your last 7 days`).
    mutating func beginProgress(
        _ spinning: String,
        column: Int,
        cells: Int,
        progress: @escaping @Sendable () -> (done: Int64, total: Int64)?,
        tail: @escaping @Sendable (_ done: Int64, _ total: Int64) -> String
    ) {
        if open != nil { abandon() }
        let started = clock.nowNs()
        var spinner: DispatchSourceTimer?
        if animate {
            let ink = self.ink
            let padded = spinning.count >= column ? spinning + " " : spinning.padding(toLength: column, withPad: " ", startingAt: 0)
            spinner = startSpinner(spinning, began: started) { frame in
                guard let now = progress(), now.total > 0 else { return nil }
                let done = min(now.done, now.total)
                return "\(ink.command(frame)) \(padded)\(ink.meter(Double(done) / Double(now.total), width: cells))"
                    + ink.detail("  " + tail(done, now.total))
            }
        }
        open = OpenStep(started: started, spinner: spinner)
    }

    /// Megabytes as install.sh writes them: `38`, or `4.2` under ten.
    static func megabytes(_ bytes: Int64) -> String {
        let bytes = max(0, bytes)
        if bytes < 10_000_000 {
            let tenths = (bytes + 50_000) / 100_000
            return "\(tenths / 10).\(tenths % 10)"
        }
        return "\((bytes + 500_000) / 1_000_000)"
    }

    /// A step `begin` started is still spinning.
    var stepOpen: Bool { open != nil }

    private mutating func paint(_ end: InkStepEnd) {
        if case .stopped = end { groupStepFinished(failed: true) } else if case .none = end {} else { groupStepFinished(failed: false) }
        switch end {
        case .none:
            return
        case .done(let padded, let detail):
            // A column-padded word with nothing after it keeps no trailing spaces.
            let words = detail == nil ? String(padded.reversed().drop { $0 == " " }.reversed()) : padded
            let tail = detail.map { " " + ink.detail($0) } ?? ""
            let final = "\(margin)\(ink.done) \(words)\(tail)"
            if animate {
                // The pop: the ✓ lands grey, then turns green.
                emit("\r\u{1B}[2K\(margin)\(ink.detail("✓")) \(words)\(tail)")
                clock.sleep(ns: InkMotion.popNs)
                emit("\r\u{1B}[2K")
            }
            emit(final + "\n")
            transcript += final + "\n"
        case .watched(let words):
            let final = "\(margin)\(ink.watched) \(words)"
            emit(final + "\n")
            transcript += final + "\n"
        case .stopped(let words):
            let final = "\(margin)\(ink.stopped) \(words)"
            emit(final + "\n")
            transcript += final + "\n"
        case .plain(let text):
            emit(text + "\n")
            transcript += text + "\n"
        }
        if animate { clock.sleep(ns: InkMotion.afterDoneNs) }
    }

    /// `[0.4s]` for a step's detail, or nil under 100 ms.
    func timing(_ seconds: Double) -> String? {
        Ink.worthTiming(seconds)
    }

    // MARK: Painting

    private func emit(_ chunk: String) {
        queue.sync { sink(chunk) }
    }

    /// `drawn`: the whole line after the margin for a frame, or nil for the
    /// plain `⠋ text…`.
    private func startSpinner(
        _ text: String, began: UInt64, drawn: (@Sendable (String) -> String?)? = nil
    ) -> DispatchSourceTimer {
        let frames = Ink.spinnerFrames
        let ink = self.ink
        let clock = self.clock
        let sink = self.sink
        let margin = self.margin
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(InkMotion.frameNs)))
        timer.setEventHandler {
            let tick = Int((clock.nowNs() &- began) / InkMotion.frameNs)
            let frame = frames[tick % frames.count]
            if let line = drawn?(frame) {
                sink("\r\u{1B}[2K\(margin)\(line)")
            } else {
                sink("\r\u{1B}[2K\(margin)\(ink.command(frame)) \(text)\(ink.detail("…"))")
            }
        }
        timer.resume()
        return timer
    }

    // MARK: Rewriting a line above

    /// Screen rows this writer's finished lines take now: a folded group's
    /// lines are gone from the screen (they stay in the transcript).
    var rowsWritten: Int { Self.rows(transcript, columns: columns) - foldedRows }
    private var foldedRows = 0

    /// Rewrites the finished line `rowsUp` rows above the line now being
    /// written (a header's count falling to 0), with the cursor and any
    /// spinner left where they are. Motion only: a pipe keeps the line as
    /// it was first written. A line that scrolled away is left alone.
    func rewrite(rowsUp: Int, _ text: String) {
        guard animate, rowsUp > 0, screenRows == 0 || rowsUp < screenRows else { return }
        emit("\u{1B}7\r\u{1B}[\(rowsUp)A\u{1B}[2K\(text)\u{1B}8")
    }

    /// Holds the screen still for `ns` (a card held so it can be read).
    func hold(ns: UInt64) {
        if animate { clock.sleep(ns: ns) }
    }

    // MARK: Folding groups

    /// Starts a group of `steps` steps that folds into one line when they
    /// all pass (the bold look). The tab's progress bar follows the steps
    /// where the terminal has one.
    /// `secondsAgo`: the group began before this process did (install.sh
    /// got the guard first), so its time counts from then.
    /// `priorSteps`: how many of `steps` the earlier writer already finished.
    mutating func beginGroup(steps: Int, title: String? = nil, extraRows: Int = 0, secondsAgo: Double = 0, priorSteps: Int = 1) {
        let now = clock.nowNs()
        let ago = UInt64(max(0, min(secondsAgo, 600)) * 1_000_000_000)
        group = OpenGroup(
            transcriptStart: transcript.endIndex, total: max(1, steps), finished: extraRows > 0 ? max(0, min(priorSteps, steps)) : 0,
            started: now > ago ? now - ago : 0, extraRows: extraRows)
        if animate {
            if let title { emit(powers.titleSequence(title)) }
            emit(powers.progressSequence(0))
        }
    }

    /// Ends the group. With motion the step lines are replaced by
    /// `✓ summary  N steps [1.2s]` (shimmer once) and the grey `detail`
    /// under it; without motion the steps stay and the summary follows, so
    /// a pipe keeps every line. Returns the group's seconds.
    @discardableResult
    mutating func foldGroup(_ summary: String, detail: String? = nil, notify: String? = nil) -> Double {
        guard let current = group else {
            verdict("\(ink.done) \(summary)")
            return 0
        }
        group = nil
        let seconds = Double(clock.nowNs() &- current.started) / 1_000_000_000
        let steps = current.total == 1 ? "1 step" : "\(current.total) steps"
        let time = ink.timingIfWorthIt(seconds).map { " " + $0 } ?? ""
        let line = "\(ink.done) \(ink.name(summary))  \(ink.detail(steps))\(time)"
        if animate {
            let own = Self.rows(String(transcript[current.transcriptStart...]), columns: columns)
            let rows = own + current.extraRows
            if rows > 0 { emit("\r\u{1B}[\(rows)A\u{1B}[J") }
            foldedRows += own
            emit(powers.progressSequence(nil))
            if seconds >= 15, let notify {
                emit(powers.notifySequence(title: "rv", body: notify))
            }
        }
        verdict(line)
        if let detail { self.detail(detail) }
        return seconds
    }

    /// Ends the group without folding (a step needs the person): the
    /// steps stay as they are and the tab's bar goes away.
    mutating func dropGroup() {
        guard group != nil else { return }
        group = nil
        if animate { emit(powers.progressSequence(nil)) }
    }

    /// A group step finished: the tab's bar moves on.
    private mutating func groupStepFinished(failed: Bool) {
        guard animate, var current = group else { return }
        current.finished += 1
        group = current
        emit(failed ? powers.progressFailed() : powers.progressSequence(Double(current.finished) / Double(current.total)))
    }

    /// Screen rows `text`'s lines take at `columns` wide.
    static func rows(_ text: String, columns: Int) -> Int {
        text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().reduce(0) { sum, line in
            let width = Ink.visibleWidth(String(line))
            guard columns > 0, width > columns else { return sum + 1 }
            return sum + (width + columns - 1) / columns
        }
    }

    /// One pass of a light-green window across the line's visible text.
    private func sweep(_ text: String) {
        let plain = Array(Self.stripEscapes(text))
        guard plain.isEmpty == false else { return }
        let width = InkMotion.shimmerWidth
        let positions = plain.count + width * 2
        let frameCount = max(1, Int(InkMotion.shimmerNs / InkMotion.shimmerFrameNs))
        let reset = ink.palette.reset
        for frame in 0..<frameCount {
            let head = frame * positions / frameCount - width
            var out = "\r\u{1B}[2K"
            for (index, character) in plain.enumerated() {
                if index >= head, index < head + width {
                    out += InkMotion.shimmerInk + String(character) + reset
                } else {
                    out += String(character)
                }
            }
            emit(out)
            clock.sleep(ns: InkMotion.shimmerFrameNs)
        }
    }

    /// The visible text of an inked line (SGR escapes removed).
    static func stripEscapes(_ text: String) -> String {
        var out = ""
        var inEscape = false
        var sawBracket = false
        for character in text {
            if inEscape {
                if sawBracket == false {
                    sawBracket = character == "["
                    if sawBracket == false { inEscape = false }
                    continue
                }
                if character.isLetter { inEscape = false; sawBracket = false }
                continue
            }
            if character == "\u{1B}" { inEscape = true; continue }
            out.append(character)
        }
        return out
    }
}

extension Ink {
    /// `[0.4s]`, unpainted, only for work of 100 ms or more; nil for a
    /// quicker step (the one look: never `[0ms]`). The grey comes from
    /// whoever draws the detail; `timingIfWorthIt` paints it itself.
    static func worthTiming(_ seconds: Double?) -> String? {
        guard let seconds, seconds >= 0.1 else { return nil }
        return Ink.timing(seconds)
    }
}
