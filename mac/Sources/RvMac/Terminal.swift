// Agents the app started: each is `rv <agent>` in a terminal of its own,
// the same screen the person would get in Terminal, inside the window.

import AppKit
import Observation
import SwiftTerm
import SwiftUI

@MainActor
final class AgentSession: NSObject, Identifiable, LocalProcessTerminalViewDelegate {
    let id = UUID()
    let agent: String
    let folder: URL
    let arguments: [String]
    let view: LocalProcessTerminalView
    private(set) var exitCode: Int32?
    private(set) var running = false
    var onEnd: (() -> Void)?

    init(agent: String, folder: URL, arguments: [String] = []) {
        self.agent = agent
        self.folder = folder
        self.arguments = arguments
        view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 480, height: 460))
        super.init()
        view.processDelegate = self
        view.nativeBackgroundColor = NSColor(red: 5 / 255, green: 5 / 255, blue: 7 / 255, alpha: 1)
        view.nativeForegroundColor = NSColor(white: 0.86, alpha: 1)
        view.font = NSFont(name: "GeistMono-Regular", size: 12.5) ?? .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.caretColor = NSColor(red: 0.56, green: 0.69, blue: 1, alpha: 1)
    }

    var title: String { "rv \(agent)" }

    func start() {
        guard let rv = Rv.binary else { return }
        running = true
        view.startProcess(executable: rv, args: [agent] + arguments, environment: Rv.environmentList,
                          execName: "rv", currentDirectory: folder.path)
    }

    func stop() {
        view.terminate()
    }

    /// Whether this session is the one behind a card.
    func matches(_ job: Job) -> Bool {
        guard job.who.lowercased() == agent else { return false }
        guard let project = job.project else { return false }
        let here = folder.standardizedFileURL.path
        return project == here || here.hasPrefix(project + "/") || project.hasPrefix(here + "/")
    }

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor in
            self.running = false
            self.exitCode = exitCode
            self.onEnd?()
        }
    }
}

@Observable
@MainActor
final class Sessions {
    private(set) var all: [AgentSession] = []
    /// Bumped when one ends, so that views look again.
    private(set) var changes = 0

    func start(agent: String, folder: URL) -> AgentSession {
        let session = AgentSession(agent: agent, folder: folder)
        session.onEnd = { [weak self] in self?.changes += 1 }
        all.append(session)
        session.start()
        changes += 1
        return session
    }

    func session(for job: Job) -> AgentSession? {
        all.last { $0.matches(job) }
    }

    /// A command that only a person may run, such as letting a held file in,
    /// in a terminal of its own.
    func person(_ arguments: [String], in folder: URL) -> AgentSession {
        let session = AgentSession(agent: arguments.first ?? "", folder: folder, arguments: Array(arguments.dropFirst()))
        session.onEnd = { [weak self] in self?.changes += 1 }
        session.start()
        return session
    }
}

struct TerminalPane: NSViewRepresentable {
    let session: AgentSession

    func makeNSView(context: Context) -> NSView {
        let holder = NSView()
        holder.wantsLayer = true
        attach(session.view, to: holder)
        return holder
    }

    func updateNSView(_ holder: NSView, context: Context) {
        if session.view.superview !== holder {
            holder.subviews.forEach { $0.removeFromSuperview() }
            attach(session.view, to: holder)
        }
    }

    private func attach(_ view: NSView, to holder: NSView) {
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 10),
            view.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -10),
            view.topAnchor.constraint(equalTo: holder.topAnchor, constant: 8),
            view.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -8),
        ])
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
    }
}
