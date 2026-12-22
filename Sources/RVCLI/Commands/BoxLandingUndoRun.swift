import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `rv undo` after a box landed (approved 19 Dec 2026, choice 2): the whole
/// landing goes back, once you say so. Enter is yes.
enum BoxLandingUndoRun {
    /// The newest landing in the project `cwd` is in, newer than `since`,
    /// that undo can still take back; nil when a box is open there again.
    static func latest(cwd: String, home: HomeDirectory, newerThan since: Date?, now: Date = Date()) -> BoxLandingRecord? {
        #if os(macOS)
        guard let canonical = BoxRun.canonical(cwd) else { return nil }
        let log = BoxLandingLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
        guard let record = log.records().last(where: {
            ($0.project == canonical || canonical.hasPrefix($0.project + "/")) && $0.undone == false && $0.undo != nil
        }), log.latest(in: record.project, now: now) == record
        else { return nil }
        if let since, record.landedAt < since { return nil }
        guard WorkspaceHosts.inspect(project: record.project) == .absent else { return nil }
        return record
        #else
        return nil
        #endif
    }

    /// Asks, then puts the project back. Needs a terminal.
    static func run(_ record: BoxLandingRecord, home: HomeDirectory, palette: Palette, terminal: Bool) throws {
        let ink = Ink(palette)
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        guard let files = BoxLandingUndo.files(record) else {
            print(BoxEndRender.undoExpired(ink), terminator: "")
            throw ExitCode(1)
        }
        let place = BoxEnd.place(record.project, home: BoxRun.canonical(home.rawValue))
        let question = BoxEndRender.undoQuestion(record, files: files, place: place, now: Date(), ink: ink)
        guard terminal else {
            print(question.components(separatedBy: "\n").dropLast().joined(separator: "\n"))
            print("  " + ink.detail("put them back from your terminal: ") + ink.command("rv undo"))
            throw ExitCode(1)
        }
        _ = tcflush(STDIN_FILENO, TCIFLUSH)
        print(question, terminator: "")
        let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
        guard answer.isEmpty || answer == "y" || answer == "yes" else {
            print("  Nothing changed.")
            return
        }
        let began = Date()
        switch BoxLandingUndo.undo(
            record, trash: BoxTrash(configDirectory: configDirectory),
            log: BoxLandingLog(configDirectory: configDirectory), now: began)
        {
        case .undone(let count, _):
            print(BoxEndRender.undone(record, files: count, seconds: Date().timeIntervalSince(began), ink: ink),
                  terminator: "")
        case .expired:
            print(BoxEndRender.undoExpired(ink), terminator: "")
            throw ExitCode(1)
        case .failed(let path):
            print(BoxEndRender.undoFailed(path, ink: ink), terminator: "")
            throw ExitCode(1)
        }
    }
}
