import ArgumentParser
import Foundation
import RVTheme
import RVUndo
import enum RVDomain.PathText

/// `rv undo` for a copy of files outside the project, in the words and
/// motion of the launch mockup ("rv undo, outside the project"):
///
///     ✓ Newest copy: cp report.pdf ~/Downloads/report.pdf  codex · 1m ago
///
///       Put the old ~/Downloads/report.pdf back?  [y/N] y
///     ✓ Put back report.pdf  the new one is report.pdf.from-agent [0.1s]
enum UndoOutsideFlow {
    static func run(
        _ manifest: UndoManifest, store: UndoStore, screen: UndoScreen, palette: Palette, now: Date, terminal: Bool
    ) throws {
        var steps = InkSteps.stdout(palette: palette)
        steps.step("Finding the newest copy", { () }, end: { _, _ in
            .done(
                "Newest copy: \(UndoText.plain(manifest.command))",
                detail: "\(UndoText.plain(manifest.host)) · \(KeysGlance.ago(manifest.createdAt, now: now))")
        })
        manifest.notes.forEach { steps.detail(UndoText.plain($0)) }
        guard terminal else {
            screen.needsTerminal().forEach { print($0) }
            throw ExitCode(1)
        }
        steps.line()
        print(question(manifest.paths, screen: screen), terminator: "")
        // No is the default: putting a file back is the person's call.
        let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard answer == "y" || answer == "yes" else {
            print("  Nothing changed.")
            return
        }
        let restored = steps.step(
            "Putting it back",
            { () -> Result<UndoRestoreOutcome, UndoRestoreRefusal> in
                do throws(UndoRestoreRefusal) {
                    return .success(try UndoRestore.restore(manifest, from: store, into: ""))
                } catch {
                    return .failure(error)
                }
            },
            end: { result, seconds in
                switch result {
                case .success(.putBack(let files)):
                    let beside = besideWords(files)
                    return .done(putBackWords(files), detail: [beside, Ink.worthTiming(seconds)].compactMap { $0 }.joined(separator: " "))
                case .success:
                    return .done("Put back", detail: Ink.worthTiming(seconds))
                case .failure(let refusal):
                    return .stopped(UndoText.plain(refusal.note))
                }
            })
        if case .failure = restored { throw ExitCode(1) }
    }

    /// `  Put the old ~/Downloads/report.pdf back?  [y/N] `
    static func question(_ paths: [String], screen: UndoScreen) -> String {
        let first = paths.first.map { screen.shown(UndoText.plain($0)) } ?? ""
        let more = paths.count > 1 ? " and \(paths.count - 1) more" : ""
        return "  Put the old \(first)\(more) back?  \(screen.ink.detail("[y/N]")) "
    }

    /// `Put back report.pdf`, or `Put back 3 files`.
    static func putBackWords(_ files: [UndoPutBack]) -> String {
        guard files.count == 1, let file = files.first else { return "Put back \(files.count) files" }
        return "Put back \(UndoText.plain(PathText.lastComponent(file.path)))"
    }

    /// `the new one is report.pdf.from-agent`, or nil when nothing was in
    /// the way.
    static func besideWords(_ files: [UndoPutBack]) -> String? {
        let names = files.compactMap(\.beside).map(UndoText.plain)
        guard names.isEmpty == false else { return nil }
        return names.count == 1 ? "the new one is \(names[0])" : "the new ones are \(names.joined(separator: ", "))"
    }
}
