import Foundation
import Testing
@testable import RVIsolation
import RVHooks

@Suite("rv review in boxes: the setting, the script in the tools share, Claude's hooks")
struct BoxReviewTests {
    private func temporary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rv-review-\(UUID().uuidString)", isDirectory: true)
    }

    private func commands(_ settings: [String: Any], _ event: String) -> [String] {
        let groups = (settings["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
        return groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
    }

    @Test("off unless review.json says on")
    func setting() throws {
        let config = temporary()
        defer { try? FileManager.default.removeItem(at: config) }
        #expect(BoxCodeReview.isOn(configDirectory: config) == false)
        try BoxCodeReview.set(true, configDirectory: config)
        #expect(BoxCodeReview.isOn(configDirectory: config))
        try BoxCodeReview.set(false, configDirectory: config)
        #expect(BoxCodeReview.isOn(configDirectory: config) == false)
        try Data("{\"on\": \"yes\"}".utf8).write(to: BoxCodeReview.settingFile(configDirectory: config))
        #expect(BoxCodeReview.isOn(configDirectory: config) == false)
    }

    @Test("the script lands executable in the tools share, once")
    func install() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(BoxCodeReview.installScript(stateRoot: root.path))
        let path = root.appendingPathComponent("guest/rv-review").path
        #expect(FileManager.default.isExecutableFile(atPath: path))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(BoxReviewScript.bytes))
        #expect(BoxCodeReview.installScript(stateRoot: root.path))
        #expect(BoxCodeReview.installScript(stateRoot: root.path, bytes: Array("#!/bin/sh\n".utf8)))
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "#!/bin/sh\n")
    }

    @Test("the embedded script is rv-review.py")
    func embedded() {
        let text = String(decoding: BoxReviewScript.bytes, as: UTF8.self)
        #expect(text.hasPrefix("#!/usr/bin/env python3"))
        #expect(text.contains("MODEL = \"claude-opus-5-5\""))
        #expect(text.contains("EFFORT = \"high\""))
    }

    @Test("review on adds Stop and SessionStart hooks once, beside rv's turn hooks")
    func hooksOn() throws {
        let once = BoxTurnHooks.claude([:], review: true)
        let twice = BoxTurnHooks.claude(once, review: true)
        #expect(commands(twice, "Stop") == [BoxTurnVerb.hookCommand, "[ ! -x /.rv/rv-review ] || /.rv/rv-review stop"])
        #expect(commands(twice, "SessionStart") == [BoxTurnVerb.startHookCommand, "[ ! -x /.rv/rv-review ] || /.rv/rv-review start"])
        let stop = try #require((twice["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
        #expect((stop.last?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int == 600)
    }

    @Test("review off adds no review hooks")
    func hooksOff() {
        let off = BoxTurnHooks.claude(["hooks": ["Stop": [["hooks": [["type": "command", "command": "say done"]]]]]])
        #expect(commands(off, "Stop") == ["say done", BoxTurnVerb.hookCommand])
        #expect(commands(off, "SessionStart") == [BoxTurnVerb.startHookCommand])
    }

    @Test("only Claude gets review hooks")
    func onlyClaude() {
        let home = BoxHomeStagingPlan(files: [])
        #expect(BoxTurnHooks.files(.pi, over: home, review: true).isEmpty)
        let claude = BoxTurnHooks.files(.claude, over: home, review: true)
        #expect(claude.count == 1)
        #expect(String(decoding: claude[0].contents, as: UTF8.self).contains("rv-review stop"))
    }
}
