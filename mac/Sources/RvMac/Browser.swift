// The browser of a box, in the window. rv opens its own page for it (the
// same one `rv browser` opens) and the app shows that page. Taking over and
// giving back happen on the page, which only rv's page can ask of the box.

import Observation
import SwiftUI
import WebKit

@Observable
@MainActor
final class BoxBrowser {
    enum State: Equatable { case idle, opening, open(URL), failed(String) }

    private(set) var state: State = .idle
    private(set) var project: String?
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var buffer = Data()

    func open(project: String) {
        if self.project == project, case .open = state { return }
        close()
        self.project = project
        guard let rv = Rv.binary else { state = .failed("rv is not installed."); return }
        state = .opening
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null", rv, "app", "browser"]
        process.environment = Rv.environment
        process.currentDirectoryURL = URL(fileURLWithPath: project)
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            Task { @MainActor in self?.take(data) }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if case .open = self.state { self.state = .failed("The box's browser closed.") }
                if self.state == .opening { self.state = .failed("The box's browser didn't answer.") }
                self.process = nil
            }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func close() {
        process?.terminate()
        process = nil
        buffer = Data()
        state = .idle
        project = nil
    }

    private func take(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0x0A) {
            var line = buffer[buffer.startIndex..<end]
            buffer.removeSubrange(buffer.startIndex...end)
            if line.last == 0x0D { line = line.dropLast() }
            guard let said = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if let window = said["window"] as? String, let url = URL(string: window) {
                state = .open(url)
            } else if let error = (said["error"] as? String) ?? (said["message"] as? String) {
                state = .failed(error)
            }
        }
    }
}

struct WebPane: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.setValue(false, forKey: "drawsBackground")
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if view.url?.absoluteString.hasPrefix(url.absoluteString.components(separatedBy: "#").first ?? "") != true {
            view.load(URLRequest(url: url))
        }
    }
}
