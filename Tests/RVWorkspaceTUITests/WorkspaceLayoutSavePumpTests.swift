#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import RVWorkspaceTUI

private func savePumpFixture() throws -> (URL, URL) {
    let temporary = FileManager.default.temporaryDirectory.path
    guard let canonicalTemporary = realpath(temporary, nil) else {
        throw WorkspaceLayoutStoreError.invalidProject
    }
    defer { free(canonicalTemporary) }
    let root = URL(fileURLWithPath: String(cString: canonicalTemporary))
        .appendingPathComponent("rv-save-pump-test-\(UUID().uuidString)")
    let config = root.appendingPathComponent("config")
    let project = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    return (root, project)
}

@Test func savePumpSurvivesConcurrentKickAndSaveSync() throws {
    let (root, project) = try savePumpFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appendingPathComponent("config")
    let opened = try WorkspaceLayoutStore.open(
        canonicalOriginalProject: project.path, configurationDirectory: config
    ).session
    let session = FakeWorkspaceSession()
    let model = WorkspaceTUIModel(
        session: session,
        summary: session.summary,
        launcher: [RuntimeLaunchChoice(id: "shell", title: "shell", executable: "/bin/sh",
                                       arguments: [], hook: nil)],
        initialViewID: opened.viewID
    )
    let failures = SaveFailureBox()
    let pump = WorkspaceLayoutSavePump(model: model, layout: opened) { message in
        failures.record(message)
    }
    pump.start()
    // Two views that differ, so an unchanged view cannot skip the save, and
    // the worker keeps saving the model's own view between them.
    let final = model.snapshotView()
    let area = CellRect(x: 0, y: 0, width: 100, height: 40)
    let split = try #require(final.splittingFocusedPane(axis: .vertical, in: area))
    let zoomed = try #require(split.togglingZoom())
    #expect(split != zoomed)
    let group = DispatchGroup()
    for _ in 0..<4 {
        group.enter()
        DispatchQueue.global().async {
            for round in 0..<50 {
                pump.kick()
                pump.saveSync(round.isMultiple(of: 2) ? split : zoomed)
            }
            group.leave()
        }
    }
    group.wait()
    #expect(pump.stop() == nil)
    #expect(failures.messages.isEmpty)
    // One thread's 50 rounds alternate, so at least 50 saves change the view.
    #expect(opened.revision >= 50)
    #expect(opened.view == final, "the last save is the view on screen")
}

private final class SaveFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(message)
    }
}
#endif
