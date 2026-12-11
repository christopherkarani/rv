#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVTheme

/// rv ink's spinner: `⠋ Checking with OpenAI…` redrawn in place on stderr
/// until the work is done; `stop` erases it so the `✓ … [0.6s]` line takes
/// its place. Nothing at all when stderr is not a terminal. The frame
/// comes from the clock, so the timer's handler keeps no state.
struct InkSpinner {
    private let timer: DispatchSourceTimer?
    private let queue: DispatchQueue

    static func start(_ text: String, palette: Palette, isTerminal: Bool) -> InkSpinner {
        let queue = DispatchQueue(label: "rv.ink.spinner")
        guard isTerminal else { return InkSpinner(timer: nil, queue: queue) }
        let ink = Ink(palette)
        let frames = Ink.spinnerFrames
        let began = DispatchTime.now().uptimeNanoseconds
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(80))
        timer.setEventHandler {
            let tick = Int((DispatchTime.now().uptimeNanoseconds - began) / 80_000_000)
            let frame = frames[tick % frames.count]
            let line = "\r\u{1B}[2K\(ink.command(frame)) \(text)"
            FileHandle.standardError.write(Data(line.utf8))
        }
        timer.resume()
        return InkSpinner(timer: timer, queue: queue)
    }

    /// A spinner on stderr when stderr is a terminal a person is at.
    static func start(_ text: String, palette: Palette) -> InkSpinner {
        start(text, palette: palette, isTerminal: isatty(STDERR_FILENO) == 1)
    }

    /// Stops and erases the line. Safe to call more than once.
    func stop() {
        guard let timer, timer.isCancelled == false else { return }
        timer.cancel()
        // The handler runs on `queue`: once this returns no frame is mid-write.
        queue.sync {}
        FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8))
    }
}
