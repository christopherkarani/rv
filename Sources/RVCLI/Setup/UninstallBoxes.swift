import Foundation
import RVDomain
import RVPolicy
import RVIsolation
import RVTheme

/// A box still open when rv is about to be removed: its agent may still be
/// working, and its changes have not been brought home. Uninstall asks once
/// before touching anything; the default (and every non-terminal run) is
/// to stop and remove nothing.
enum UninstallBoxes {
    struct Open: Equatable, Sendable {
        var project: String
    }

    /// Boxes a live workspace host holds now. macOS only, like boxes.
    static func open(home: HomeDirectory) -> [Open] {
#if os(macOS)
        BoxRun.listings(home: home).filter { $0.state == .open }.map { Open(project: $0.project) }
#else
        []
#endif
    }

    /// `◐ Your box in ~/rv is still open` and how to bring it home.
    static func warning(_ boxes: [Open], home: String, ink: Ink) -> [String] {
        boxes.flatMap { box -> [String] in
            [
                "\(ink.watched) Your box in \(SetupScreenWords.tilde(box.project, home: home)) is still open",
                "  \(ink.detail("Bring its changes home first:")) \(ink.command("rv box done"))",
            ]
        }
    }

    static func refusal(ink: Ink) -> String {
        "\(ink.stopped) rv is still here: a box is open, so nothing was removed\n"
    }

    /// Closes each box through its workspace host, the close `rv box done`
    /// ends with (the host keeps the box's image when it cannot publish).
    /// False when any could not be closed: rv is then not removed.
    static func close(_ boxes: [Open]) -> Bool {
#if os(macOS)
        for box in boxes {
            guard case .live(let endpoint) = WorkspaceHosts.inspect(project: box.project),
                  case .success(let client) = WorkspaceClient.connect(endpoint),
                  case .success = client.closeWorkspace()
            else { return false }
        }
        return true
#else
        boxes.isEmpty
#endif
    }
}
