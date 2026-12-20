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
/// comes from the clock, so the timer's handler keeps no state. Like every
/// rv ink step it stays on screen at least `InkMotion.minimumStepNs`, so a
/// fast step never flashes past.
struct InkSpinner {
    private let timer: DispatchSourceTimer?
    private let queue: DispatchQueue
    private let began: UInt64

    static func start(_ text: String, palette: Palette, isTerminal: Bool) -> InkSpinner {
        let queue = DispatchQueue(label: "rv.ink.spinner")
        let began = DispatchTime.now().uptimeNanoseconds
        guard isTerminal else { return InkSpinner(timer: nil, queue: queue, began: began) }
        let ink = Ink(palette)
        let frames = Ink.spinnerFrames
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(InkMotion.frameNs)))
        timer.setEventHandler {
            let tick = Int((DispatchTime.now().uptimeNanoseconds - began) / InkMotion.frameNs)
            let frame = frames[tick % frames.count]
            let line = "\r\u{1B}[2K\(ink.command(frame)) \(text)"
            FileHandle.standardError.write(Data(line.utf8))
        }
        timer.resume()
        return InkSpinner(timer: timer, queue: queue, began: began)
    }

    /// A spinner on stderr when stderr is a terminal a person is at.
    static func start(_ text: String, palette: Palette) -> InkSpinner {
        start(text, palette: palette, isTerminal: isatty(STDERR_FILENO) == 1)
    }

    /// Stops and erases the line, once it has been up `minimumStepNs`.
    /// Safe to call more than once.
    func stop() {
        guard let timer, timer.isCancelled == false else { return }
        let shown = DispatchTime.now().uptimeNanoseconds &- began
        if shown < InkMotion.minimumStepNs {
            Thread.sleep(forTimeInterval: Double(InkMotion.minimumStepNs - shown) / 1_000_000_000)
        }
        timer.cancel()
        // The handler runs on `queue`: once this returns no frame is mid-write.
        queue.sync {}
        FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8))
    }
}
