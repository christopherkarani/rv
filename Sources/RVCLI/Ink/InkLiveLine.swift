#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVTheme

/// rv ink's live region: the running steps' spinners (`⠹ Image ━━━━──── 312
/// of 1,013 MB`), finished steps popping in above them, and a grey line
/// under them. It steps aside for a line or a question and comes back.
/// `rv claude` keeps one from its first moment until the agent draws, so
/// there is never a silent wait. When stderr is not a terminal it draws
/// nothing; a finished step is then one plain line, said at once.
struct InkLiveLine: Sendable {
    private struct State: Sendable {
        var scene = InkLiveScene()
        /// When each `scene.landing` line landed (uptime ns).
        var landedAt: [UInt64] = []
        /// How many of them a frame has drawn grey: a ✓ joins the lines
        /// above only after it was seen grey (the pop).
        var landingSeen = 0
        var paused = false
        /// Terminal lines the last frame took; 0 when nothing is drawn.
        var drawn = 0
        var stopped = false
        /// Lines written above the region since `mark`, and whether only
        /// this line wrote them (so `fold` may take them back).
        var written = 0
        var foldable = false
    }

    private let state: Locked<State>
    private let ink: Ink
    /// Whether this line draws at all (stderr is a terminal).
    let isLive: Bool

    static func start(_ text: String, palette: Palette, isTerminal: Bool) -> InkLiveLine {
        let state = Locked(State(scene: InkLiveScene(rows: [InkLiveRow(text)])))
        let ink = Ink(palette)
        guard isTerminal else { return InkLiveLine(state: state, ink: ink, isLive: false) }
        let began = DispatchTime.now().uptimeNanoseconds
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "rv.ink.live-line"))
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(InkMotion.frameNs)))
        timer.setEventHandler {
            // The frame is written under the lock, so `pause` never returns
            // with a frame half on screen.
            let now = DispatchTime.now().uptimeNanoseconds
            let tick = Int((now - began) / InkMotion.frameNs)
            let columns = Self.window().columns
            state.withLock { state in
                if state.stopped { timer.cancel() }
                guard state.paused == false, state.stopped == false else { return }
                var out = Self.erase(state.drawn)
                state.drawn = 0
                out += Self.commit(&state, now: now, columns: columns, ink: ink, all: false)
                let frame = state.scene.frame(tick: tick, columns: columns, ink: ink)
                state.landingSeen = state.scene.landing.count
                out += frame.text
                state.drawn = frame.text.isEmpty ? 0 : frame.lines
                FileHandle.standardError.write(Data(out.utf8))
            }
        }
        timer.resume()
        return InkLiveLine(state: state, ink: ink, isLive: true)
    }

    /// Lines the region itself may take under the folded lines.
    static let regionHeadroom = 6

    /// Back to the start of the first line the last frame drew, erased.
    static func erase(_ lines: Int) -> String {
        guard lines > 0 else { return "\r\u{1B}[2K" }
        return "\r\u{1B}[2K" + (lines > 1 ? String(repeating: "\u{1B}[1A\r\u{1B}[2K", count: lines - 1) : "")
    }

    /// The landed lines whose ✓ has popped (or all of them), now green and
    /// above the region for good.
    private static func commit(_ state: inout State, now: UInt64, columns: Int, ink: Ink, all: Bool) -> String {
        var out = ""
        while let first = state.scene.landing.first, let at = state.landedAt.first,
            all || (state.landingSeen > 0 && now - at >= InkMotion.popNs)
        {
            out += first.text(columns: columns, ink: ink) + "\r\n"
            state.written += 1
            state.scene.landing.removeFirst()
            state.landedAt.removeFirst()
            state.landingSeen = max(0, state.landingSeen - 1)
        }
        return out
    }

    static func window() -> (columns: Int, rows: Int) {
        var size = winsize()
        #if canImport(Glibc)
        let request = UInt(TIOCGWINSZ)
        #else
        let request = TIOCGWINSZ
        #endif
        guard ioctl(STDERR_FILENO, request, &size) == 0, size.ws_col > 0 else { return (80, 24) }
        return (Int(size.ws_col), Int(size.ws_row))
    }

    /// One unlabelled spinner row with these words; the next frame shows it.
    func set(_ text: String) {
        set(InkLiveRow(text))
    }

    func set(_ row: InkLiveRow) {
        setRows([row])
    }

    /// The running rows, top to bottom.
    func setRows(_ rows: [InkLiveRow]) {
        state.withLock { $0.scene.rows = rows }
    }

    /// The grey line under the rows; nil for none.
    func footer(_ text: String?) {
        state.withLock { $0.scene.footer = text }
    }

    /// A finished step: it pops in above the rows, then stays. Off a
    /// terminal it is one plain line, now.
    func land(_ landed: InkLanded) {
        guard isLive else {
            FileHandle.standardError.write(Data((landed.text(columns: 80, ink: ink) + "\n").utf8))
            return
        }
        state.withLock { state in
            state.scene.landing.append(landed)
            state.landedAt.append(DispatchTime.now().uptimeNanoseconds)
        }
    }

    /// From here, the lines this region writes above itself can be folded
    /// away (`fold`), as long as nothing else writes in between.
    func mark() {
        state.withLock { state in
            state.written = 0
            state.foldable = true
        }
    }

    /// Erases the region and stops drawing until `resume`. Once this returns
    /// no frame is mid-write, so the caller may print or ask; whatever it
    /// prints is not this region's, so nothing above can be folded any more.
    func pause() {
        guard isLive else { return }
        state.withLock { state in
            state.foldable = false
            Self.stepAside(&state, ink: ink)
        }
    }

    private static func stepAside(_ state: inout State, ink: Ink) {
        state.paused = true
        var out = state.drawn > 0 ? erase(state.drawn) : ""
        state.drawn = 0
        out += commit(&state, now: DispatchTime.now().uptimeNanoseconds, columns: window().columns, ink: ink, all: true)
        if out.isEmpty == false { FileHandle.standardError.write(Data(out.utf8)) }
    }

    /// Draws again, with `text` as its one row when given.
    func resume(_ text: String? = nil) {
        state.withLock { state in
            if let text { state.scene.rows = [InkLiveRow(text)] }
            state.paused = false
        }
    }

    /// Prints `text` (whole lines, `\r\n` in raw mode) where the region
    /// was. The region stays away until `resume`, so a question printed
    /// next is never drawn over.
    func say(_ text: String) {
        guard isLive else {
            FileHandle.standardError.write(Data(text.utf8))
            return
        }
        state.withLock { state in
            Self.stepAside(&state, ink: ink)
            state.written += text.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) }
            FileHandle.standardError.write(Data(text.utf8))
        }
    }

    /// Stops for good: the region is replaced by `text`, and when only
    /// this region wrote the lines since `mark` and they are all still on
    /// screen, they are taken back first. True when they were.
    @discardableResult
    func fold(_ text: String) -> Bool {
        guard isLive else {
            FileHandle.standardError.write(Data(text.utf8))
            return false
        }
        return state.withLock { state in
            state.stopped = true
            var out = Self.erase(state.drawn)
            state.drawn = 0
            out += Self.commit(&state, now: DispatchTime.now().uptimeNanoseconds, columns: Self.window().columns, ink: ink, all: true)
            // The region drew up to a few lines under them: all must still be on
            // screen, or cursor-up would stop at the top and erase the wrong ones.
            let folds = state.foldable && state.written > 0 && state.written + Self.regionHeadroom < Self.window().rows
            if folds {
                out += String(repeating: "\u{1B}[1A\r\u{1B}[2K", count: state.written)
            }
            FileHandle.standardError.write(Data((out + text).utf8))
            return folds
        }
    }

    /// Stops for good and erases the region; finished steps still popping
    /// stay. Safe to call more than once. The timer sees `stopped` on its
    /// next tick and cancels itself.
    func stop() {
        guard isLive else { return }
        state.withLock { state in
            state.stopped = true
            Self.stepAside(&state, ink: ink)
        }
    }
}
