#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVTheme

/// `rv claude`'s start as live rows that land as ✓ steps (mockup "rv claude,
/// first start v2", 2mRemSYPnLNsKg8ezDsR95):
///
///     ◆ rv claude  ~/rv-qa-box
///     ✓ Mac       Apple Silicon · macOS 26 · ready for boxes        0.3s
///     ✓ Keys      OPENAI_API_KEY as a stand-in · the real one st…   0.1s
///     ✓ MCP       wax, gh · through rv                              0.2s
///     ⠹ Image     ━━━━━━━━━━━━━━──────────── 628 of 1,013 MB    1.2 MB/s
///                 layer 10 of 15 · about 5 min left
///
///       while you wait · rv undo rewinds any turn, even one that deleted…
///
/// Several rows can run at once; each finished one pops in above them and
/// stays. When the agent draws, the steps fold into one `✓ Ready` line, the
/// line every later start shows. A quick start never shows its ✓ steps at
/// all, only the header, the spinner and Ready: they show once it turns
/// out slow (`expand`: a download, a first copy, two seconds gone). A
/// step's spinner is on screen at least `InkMotion.minimumStepNs`, so none
/// flashes past.
struct BoxStartSteps: Sendable {
    private struct Running: Sendable {
        var row: InkLiveRow
        var began: UInt64
    }

    private struct State: Sendable {
        var order: [String] = []
        var running: [String: Running] = [:]
        var headerShown = false
        /// Whether the start turned out slow and shows its steps.
        var expanded = false
        /// Steps done before then: shown at once when it does.
        var held: [InkLanded] = []
    }

    let line: InkLiveLine
    let ink: Ink
    /// `◆ rv claude  ~/rv-qa-box`.
    let header: String
    private let state = Locked(State())

    init(line: InkLiveLine, ink: Ink, header: String) {
        self.line = line
        self.ink = ink
        self.header = header
    }

    static let checkingMac = "checking this Mac"
    static let startingBox = "starting the box"

    /// `◆ rv claude  ~/rv-qa-box`, painted.
    static func header(agent: String, shownPath: String, ink: Ink) -> String {
        ink.header(agent, note: shownPath)
    }

    /// Says the header once; the steps after it can fold away.
    func showHeader() {
        let first = state.withLock { state in
            defer { state.headerShown = true }
            return state.headerShown == false
        }
        guard first else { return }
        line.say(header + "\r\n")
        line.mark()
        line.resume()
        push()
    }

    /// A step starts: its row spins with `row`'s words.
    func begin(_ label: String, _ row: InkLiveRow) {
        var row = row
        row.label = label
        state.withLock { state in
            if state.running[label] == nil { state.order.append(label) }
            state.running[label] = Running(row: row, began: DispatchTime.now().uptimeNanoseconds)
        }
        push()
    }

    /// The running step's words changed (bytes, speed); it starts when it
    /// wasn't running.
    func update(_ label: String, _ row: InkLiveRow) {
        var row = row
        row.label = label
        let known = state.withLock { state in
            guard state.running[label] != nil else { return false }
            state.running[label]?.row = row
            return true
        }
        known ? push() : begin(label, row)
    }

    func isRunning(_ label: String) -> Bool {
        state.value.running[label] != nil
    }

    /// The step is done: `✓ Label     detail      time`, after its spinner
    /// had its minimum time. A step that never spun lands at once; before
    /// the start turns out slow it is held.
    /// `wait` is how the step's minimum time passes: by default a sleep;
    /// once the agent is talking, the session's hold, which keeps reading it.
    func done(
        _ label: String, _ detail: String, seconds: Double?, short: String? = nil,
        warned: Bool = false, note: String? = nil, amber: String? = nil,
        wait: (Double) -> Void = BoxStartSteps.sleep
    ) {
        let landed = InkLanded(label, detail, seconds: seconds, short: short, warned: warned, note: note, amber: amber)
        let (shown, expanded): (UInt64?, Bool) = state.withLock { state in
            (state.running[label].map { DispatchTime.now().uptimeNanoseconds - $0.began }, state.expanded)
        }
        if expanded, let shown, shown < InkMotion.minimumStepNs, line.isLive {
            wait(Double(InkMotion.minimumStepNs - shown) / 1_000_000_000)
        }
        let lands = state.withLock { state in
            state.running[label] = nil
            state.order.removeAll { $0 == label }
            if state.expanded == false { state.held.append(landed) }
            return state.expanded
        }
        push()
        if lands { line.land(landed) }
    }

    /// The start turned out slow: the steps done so far show, and every
    /// step after lands as it finishes.
    func expand() {
        let held: [InkLanded]? = state.withLock { state in
            guard state.expanded == false else { return nil }
            state.expanded = true
            defer { state.held = [] }
            return state.held
        }
        held?.forEach(line.land)
    }

    var isExpanded: Bool { state.value.expanded }

    /// The step's row goes, with no ✓ (nothing happened in it).
    func drop(_ label: String) {
        state.withLock { state in
            state.running[label] = nil
            state.order.removeAll { $0 == label }
        }
        push()
    }

    /// The grey line under the rows; nil for none.
    func footer(_ text: String?) {
        line.footer(text)
    }

    /// The end of the start: every step folds into `text` (the Ready line,
    /// `\r\n` between lines). A start that showed steps keeps them a moment
    /// first, so the finished list is seen. True when the steps folded.
    /// The holds pass through `wait` (see `done`).
    @discardableResult
    func fold(_ text: String, wait: (Double) -> Void = BoxStartSteps.sleep) -> Bool {
        state.withLock { state in
            state.running = [:]
            state.order = []
        }
        push()
        line.footer(nil)
        let expanded = isExpanded
        if expanded, line.isLive { wait(Double(Self.listHoldNs) / 1_000_000_000) }
        let folded = line.fold(text)
        // The agent's screen comes next and may take the whole window:
        // Ready stays long enough to be read first.
        if line.isLive { wait(Double(expanded ? Self.readyHoldNs : Self.quickReadyHoldNs) / 1_000_000_000) }
        return folded
    }

    /// A plain wait, for steps that land before the agent talks.
    static func sleep(_ seconds: Double) {
        guard seconds > 0 else { return }
        usleep(useconds_t(seconds * 1_000_000))
    }

    /// How long a finished list of steps stays before it folds.
    static let listHoldNs: UInt64 = 350_000_000
    /// How long Ready stays before the agent draws: after a slow start,
    /// and after a quick one.
    static let readyHoldNs: UInt64 = 700_000_000
    static let quickReadyHoldNs: UInt64 = 300_000_000
    /// A launch still going after this long shows its steps.
    static let expandAfter = 3.0

    private func push() {
        let rows = state.withLock { state in state.order.compactMap { state.running[$0]?.row } }
        line.setRows(rows)
    }

    /// `Apple Silicon · macOS 26 · ready for boxes`.
    static var macDetail: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let chip = "Apple Silicon · "
        #else
        let chip = ""
        #endif
        return "\(chip)macOS \(version.majorVersion) · ready for boxes"
    }

    /// The agent's name on its ✓ line: `Claude`, `Codex`, `OpenCode`.
    static func agentLabel(_ agent: String) -> String {
        switch agent {
        case "opencode": "OpenCode"
        case "agy": "Agy"
        default: agent.prefix(1).uppercased() + agent.dropFirst()
        }
    }
}
