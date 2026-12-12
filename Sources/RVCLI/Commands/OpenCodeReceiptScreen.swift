import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// `rv opencode`'s run receipt, printed when OpenCode exits, before the
/// box review, in rv ink:
///
///     ✓ OpenCode done [4m 12s]
///     $0.41 · 38.2k tokens · 5 steps · claude-sonnet-4.5
///
/// and after the review:
///
///     > Undo a step: rv undo
///     > See the run: rv log
///
/// The numbers come from the box (``OpenCodeRunReceipt``); when the box
/// cannot say (the cage, an older holder or image, no receipt for this
/// launch) only the done line shows. rv's stops and asks happen on the Mac
/// side of the wall, never in the box, so a box receipt has no `✕ · ◐`
/// line; ``lines(_:seconds:stops:asks:ink:)`` prints it when it has them.
struct OpenCodeReceiptScreen {
    let ink: Ink

    func lines(_ receipt: OpenCodeRunReceipt?, seconds: Double, stops: Int = 0, asks: Int = 0) -> [String] {
        var lines = [ink.doneLine("OpenCode done", seconds: seconds)]
        if let receipt {
            var parts: [String] = []
            if let cost = receipt.cost { parts.append(Self.cost(cost)) }
            if let tokens = receipt.tokens, tokens > 0 { parts.append("\(Self.tokens(tokens)) tokens") }
            if let turns = receipt.turns { parts.append(turns == 1 ? "1 step" : "\(turns) steps") }
            if let model = receipt.model { parts.append(model) }
            if parts.isEmpty == false { lines.append(ink.detail(parts.joined(separator: " · "))) }
        }
        if stops > 0 || asks > 0 {
            var moments: [String] = []
            if stops > 0 { moments.append("\(ink.stopped) \(stops) stopped") }
            if asks > 0 { moments.append("\(ink.watched) \(asks) asked") }
            lines.append(moments.joined(separator: ink.detail(" · ")))
        }
        return lines
    }

    func hints() -> [String] {
        [ink.hint("Undo a step:", command: "rv undo"), ink.hint("See the run:", command: "rv log")]
    }

    static func cost(_ value: Double) -> String {
        value < 0.01 ? "<$0.01" : String(format: "$%.2f", value)
    }

    static func tokens(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1000 { return String(format: "%.1fk", Double(count) / 1000) }
        return String(count)
    }
}

/// The imperative side: asks the project's holder for the newest receipt
/// (``BoxTurnVerb/runs``). Nil whenever the box does not answer.
enum OpenCodeReceiptFetch {
    static func fetch(project: String, launchedAt: Date) -> OpenCodeRunReceipt? {
        #if os(macOS)
        guard let target = UndoTurns.target(cwd: project), let helper = MicroVMHelper.locate(workspace: project),
            let ran = BoxTurnHelper.run(
                BoxTurns.helperArguments(helper: helper, id: target.id, project: target.project, verb: .runs)),
            ran.status == 0, let receipt = OpenCodeRunReceipt.parse(ran.stdout), receipt.isFrom(launchAt: launchedAt)
        else { return nil }
        return receipt
        #else
        return nil
        #endif
    }
}
