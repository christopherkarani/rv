import Dispatch
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme

/// `rv box list` open at the person's terminal: draws ``BoxBoard``, reads
/// keys, and closes boxes beside them. The rows show at once from rv's own
/// records; what each VM holds is read behind them.
enum BoxBoardRun {
    /// What the screen needs from the machine.
    struct Seams: Sendable {
        /// The rows now; `memory` false skips the slow part.
        var read: @Sendable (_ memory: Bool) -> [BoxRow]
        /// Closes one. `freeing`: the owner check passed.
        var close: @Sendable (_ row: BoxRow, _ freeing: Bool) -> BoxCloseRender.Outcome
        /// Touch ID for the boxes that lost their disk; the words why not,
        /// or nil once approved.
        var approve: @Sendable (_ rows: [BoxRow]) async -> String?
    }

    private enum Event: Sendable {
        case rows([BoxRow], at: Date, generation: Int)
        case notes([BoxBoard.Note])
        case closed(String)
        case finished
    }

    /// Between two readings of the machine.
    static let refresh: Duration = .seconds(3)

    /// False when the terminal can't hold it open: print the list instead.
    static func run(_ rows: [BoxRow], seams: Seams, home: String?, ink: Ink) async -> Bool {
        var view = BoxListView(rows: rows, home: home, memoryKnown: false, ink: ink)
        let window = InkLiveLine.window()
        view.columns = window.columns
        // The rows, an opened one, a question and the keys must fit.
        let height = rows.reduce(0) { $0 + view.lines($1).count } + 14
        guard rows.isEmpty == false, window.columns >= 40, height <= window.rows, var screen = InkBoard.open() else {
            return false
        }
        defer { screen.close() }

        var board = BoxBoard(rows: rows, home: home, now: Date())
        let inbox = Locked<[Event]>([])
        let generation = Locked(0)
        let reader = Task.detached {
            while Task.isCancelled == false {
                let asOf = generation.value
                let rows = await offMain { seams.read(true) }
                inbox.withLock { $0.append(.rows(rows, at: Date(), generation: asOf)) }
                do { try await Task.sleep(for: refresh) } catch { return }
            }
        }
        defer { reader.cancel() }

        var shown: [String] = []
        let began = DispatchTime.now().uptimeNanoseconds
        while true {
            for event in inbox.withLock({ events in
                defer { events = [] }
                return events
            }) {
                switch event {
                case .rows(let rows, let at, let asOf):
                    // Read before a box closed: it would bring it back.
                    guard board.busy == false, asOf == generation.value else { continue }
                    board.update(rows, now: at)
                    view.memoryKnown = true
                case .notes(let notes): board.notes = notes
                case .closed(let id): board.remove(id)
                case .finished:
                    generation.withLock { $0 += 1 }
                    board.busy = false
                    screen.dropTyped()
                }
            }
            view.rows = board.rows
            view.now = board.now
            let window = InkLiveLine.window()
            view.columns = window.columns
            let tick = Int((DispatchTime.now().uptimeNanoseconds - began) / InkMotion.frameNs)
            var lines = board.lines(view, spinner: Ink.spinnerFrames[tick % Ink.spinnerFrames.count])
            // Never taller than the window: a frame's top must stay reachable.
            if lines.count > window.rows - 1 { lines = Array(lines.suffix(max(1, window.rows - 1))) }
            if lines != shown {
                screen.draw(lines)
                shown = lines
            }
            // The last box closed: nothing is left to keep the list open for.
            if board.rows.isEmpty, board.busy == false { return true }

            guard let bytes = screen.key(within: board.busy ? 80 : 250) else { continue }
            switch board.press(BoxBoard.key(bytes)) {
            case .none: break
            case .leave:
                screen.draw(view.text().split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init))
                return true
            case .close(let picked):
                board.busy = true
                let now = board.now
                Task.detached {
                    await close(picked, seams: seams, home: home, now: now) { event in
                        inbox.withLock { $0.append(event) }
                    }
                }
            }
        }
    }

    /// Closes the picked rows one after another, a line each.
    private static func close(
        _ rows: [BoxRow], seams: Seams, home: String?, now: Date, say: @Sendable (Event) -> Void
    ) async {
        var notes: [BoxBoard.Note] = []
        var rows = rows
        var freeing = false
        let lost = rows.filter { BoxRows.kind($0, now: now) == .lostDisk }
        if lost.isEmpty == false {
            say(.notes([.doing("Touch ID")]))
            if let why = await seams.approve(lost) {
                notes.append(.failed("Not freed", why))
                rows.removeAll { row in lost.contains { $0.id == row.id } }
            } else {
                notes.append(.done("Touch ID", ""))
                freeing = true
            }
        }
        var landed = false
        for row in rows {
            say(.notes(notes + [.doing(BoxCloseWords.doing(row, home: home, now: now))]))
            let began = ContinuousClock.now
            let approved = freeing
            let outcome = await offMain { seams.close(row, approved) }
            // A step stays long enough to be seen.
            let left = Duration.nanoseconds(Int64(InkMotion.minimumStepNs)) - (ContinuousClock.now - began)
            if left > .zero {
                do { try await Task.sleep(for: left) } catch { /* the screen is going away; the close is done */ }
            }
            switch outcome {
            case .failed: break
            case .landed(let files, _, _):
                landed = landed || files > 0
                say(.closed(row.id))
            case .cleared, .putBack, .uncovered, .freed, .tidied: say(.closed(row.id))
            }
            notes.append(BoxCloseWords.note(row, outcome, home: home))
            say(.notes(notes))
        }
        if landed { notes.append(.next(command: "rv undo", words: "in that folder, takes the landing back")) }
        say(.notes(notes))
        say(.finished)
    }

    /// Slow, blocking work off Swift's own few threads.
    private static func offMain<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}

#if os(macOS)
extension BoxBoardRun.Seams {
    static func live(home: HomeDirectory, shownHome: String?, configDirectory: URL) -> Self {
        let steps = BoxLastStep(stateRoot: MicroVMHelper.stateRoot(home: home.rawValue))
        return Self(
            read: { memory in
                BoxRows.rows(
                    steps.fill(BoxRun.listings(home: home, memory: memory)), stranded: BoxRun.strandedNow(), now: Date())
            },
            close: { row, freeing in
                let now = Date()
                guard case .box(let box) = row, BoxRows.kind(row, now: now).isLive == false else {
                    return BoxCloseRun.close(row, freeing: freeing, now: now, configDirectory: configDirectory)
                }
                // The person was not asked about an agent: one that came
                // since the row was read keeps working.
                let fresh = BoxRun.listings(home: home, memory: false).first { $0.project == box.project }
                if let fresh, BoxRows.kind(fresh, now: now).isLive {
                    return .failed("an agent just started in it. Press x again to end it")
                }
                return BoxCloseRun.close(row, freeing: freeing, now: now, configDirectory: configDirectory)
            },
            approve: { rows in
                do {
                    try await OwnerConfirmation.check(
                        BoxCloseWords.freeSummary(rows, home: shownHome, now: Date()), announce: false)
                    return nil
                } catch {
                    return "it wasn't approved, so nothing changed"
                }
            })
    }
}
#endif
