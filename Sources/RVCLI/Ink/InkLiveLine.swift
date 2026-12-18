#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVTheme

/// rv ink's spinner whose words can change while it spins
/// (`⠋ Getting the agent image  312 of 1,010 MB · 1.2 MB/s`), and that can
/// step aside for a line or a question and come back. `rv claude` keeps one
/// from its first moment until the agent draws, so there is never a silent
/// wait. Nothing at all when stderr is not a terminal.
struct InkLiveLine: Sendable {
    private struct State: Sendable {
        var text: String
        var paused = false
        var drawn = false
        var stopped = false
    }

    private let state: Locked<State>
    /// Whether this line draws at all (stderr is a terminal).
    let isLive: Bool

    static func start(_ text: String, palette: Palette, isTerminal: Bool) -> InkLiveLine {
        let state = Locked(State(text: text))
        guard isTerminal else { return InkLiveLine(state: state, isLive: false) }
        let ink = Ink(palette)
        let frames = Ink.spinnerFrames
        let began = DispatchTime.now().uptimeNanoseconds
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "rv.ink.live-line"))
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(InkMotion.frameNs)))
        timer.setEventHandler {
            // The frame is written under the lock, so `pause` never returns
            // with a frame half on screen.
            let tick = Int((DispatchTime.now().uptimeNanoseconds - began) / InkMotion.frameNs)
            state.withLock { state in
                if state.stopped { timer.cancel() }
                guard state.paused == false, state.stopped == false else { return }
                state.drawn = true
                let frame = frames[tick % frames.count]
                FileHandle.standardError.write(Data("\r\u{1B}[2K\(ink.command(frame)) \(state.text)".utf8))
            }
        }
        timer.resume()
        return InkLiveLine(state: state, isLive: true)
    }

    /// New words; the next frame shows them.
    func set(_ text: String) {
        state.withLock { $0.text = text }
    }

    /// Erases the line and stops drawing until `resume`. Once this returns
    /// no frame is mid-write, so the caller may print or ask.
    func pause() {
        guard isLive else { return }
        state.withLock { state in
            state.paused = true
            if state.drawn { FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8)) }
            state.drawn = false
        }
    }

    /// Draws again, with `text` when given.
    func resume(_ text: String? = nil) {
        state.withLock { state in
            if let text { state.text = text }
            state.paused = false
        }
    }

    /// Prints `text` (whole lines) where the spinner was. The spinner stays
    /// away until `resume`, so a question printed next is never drawn over.
    func say(_ text: String) {
        pause()
        FileHandle.standardError.write(Data(text.utf8))
    }

    /// Stops for good and erases the line. Safe to call more than once.
    /// The timer sees `stopped` on its next tick and cancels itself.
    func stop() {
        state.withLock { $0.stopped = true }
        pause()
    }
}
