import Foundation
import RVTheme

/// `rv auto on`'s two-line download bar, redrawn in place on stdout:
///
///     ⠼ Getting the model  laya-ft-v2
///       ████████████░░░░░░░░  371 / 649 MB · 24 MB/s
///
/// Painted at most every 80 ms, and only for a person at a terminal
/// (`animate`); `clear` erases both lines so the ✓ line takes their place.
/// One task owns it: the fetch calls `update` in line, never concurrently.
struct AutoProgress: ~Sendable {
    private let ink: Ink
    private let animate: Bool
    private let total: Int64
    private let started = DispatchTime.now().uptimeNanoseconds
    private var painted = false
    private var lastPaint: UInt64 = 0
    static let width = 20

    init(ink: Ink, animate: Bool, total: Int64) {
        self.ink = ink
        self.animate = animate
        self.total = max(total, 1)
    }

    mutating func update(_ bytes: Int64) {
        guard animate else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard painted == false || now &- lastPaint >= 80_000_000 else { return }
        let lead = painted ? "\u{1B}[1A\r" : ""
        painted = true
        lastPaint = now
        let elapsed = Double(now &- started) / 1e9
        let paint = lead + Self.lines(bytes: bytes, total: total, elapsed: elapsed, tick: Int(now / 80_000_000), ink: ink)
        FileHandle.standardOutput.write(Data(paint.utf8))
    }

    mutating func clear() {
        guard painted else { return }
        painted = false
        FileHandle.standardOutput.write(Data("\u{1B}[1A\r\u{1B}[2K\n\u{1B}[2K\u{1B}[1A\r".utf8))
    }

    /// Both lines, each cleared first, ending on the second.
    static func lines(bytes: Int64, total: Int64, elapsed: Double, tick: Int, ink: Ink) -> String {
        let frame = Ink.spinnerFrames[tick % Ink.spinnerFrames.count]
        let done = min(max(bytes, 0), total)
        let filled = Int((Double(done) / Double(total) * Double(width)).rounded(.down))
        let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
        let rate = elapsed > 0.5 ? " · \(Int((Double(done) / 1_000_000 / elapsed).rounded())) MB/s" : ""
        let first = "\u{1B}[2K\(ink.command(frame)) Getting the model  \(ink.detail(JudgeModelPins.displayName))"
        let second = "\u{1B}[2K  \(bar)  \((done + 500_000) / 1_000_000) / \((total + 500_000) / 1_000_000) MB\(ink.detail(rate))"
        return first + "\n" + second
    }
}
