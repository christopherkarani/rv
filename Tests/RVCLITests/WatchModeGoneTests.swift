import Foundation
import RVDomain
import RVTheme
import Testing
@testable import RVCLI

/// rv 0.4.0 has one posture: `rv watch <agent>` and bare `rv guard` still
/// parse for old scripts, print one line, change nothing, and no help page
/// lists them.
@Suite("Watch mode is gone")
struct WatchModeGoneTests {
    @Test("rv watch <agent> answers with the pause line, exit 0")
    func watchAnswers() throws {
        for typed in [["watch", "claude"], ["watch", "--json", "cursor"], ["watch"], ["watch", "--help"]] {
            let answer = try #require(WatchModeGone.answer(typed))
            #expect(answer.code == 0)
            #expect(answer.text == WatchModeGone.watchLine)
        }
        #expect(WatchModeGone.watchLine.contains("watch mode is gone"))
        #expect(WatchModeGone.watchLine.contains("rv pause 10m, 30m or 1h"))
    }

    @Test("bare rv guard says every agent is guarded; rv guard <agent> keeps its alias")
    func guardAnswers() throws {
        let bare = try #require(WatchModeGone.answer(["guard"]))
        #expect(bare.code == 0)
        #expect(bare.text == WatchModeGone.guardLine)
        #expect(WatchModeGone.answer(["guard", "--json"])?.text == WatchModeGone.guardLine)
        #expect(WatchModeGone.answer(["guard", "claude"]) == nil)
        #expect(WatchModeGone.answer(["guard", "--help"]) == nil)
        #expect(CommandAlias.expanded(["guard", "claude"]) == ["host", "mode", "claude", "block"])
        for other in [[], ["host", "mode", "claude", "observe"], ["test", "watch"], ["pause", "10m"]] {
            #expect(WatchModeGone.answer(other) == nil)
        }
    }

    /// The alias table is unchanged, so rv's self-protection still reads
    /// an agent's `rv watch claude` as the loosening it always was.
    @Test("self-protection still sees the old spelling")
    func aliasTableUnchanged() {
        #expect(CommandVocabulary.expand(["watch", "claude"]) == .expanded(["host", "mode", "claude", "observe"]))
    }

    @Test("no help page lists rv watch, rv guard or rv setup --observe")
    func helpHidesThem() {
        for topic in HelpTopic.allCases {
            let text = HelpDispatch.text(topic, palette: colorOffPalette, all: true)
            for word in ["rv watch", "rv guard ", "--observe", "guard, watch"] {
                #expect(text.contains(word) == false, "rv help \(topic) still lists \(word)")
            }
        }
    }

    @Test("rv watch claude from the built rv prints the line and writes nothing")
    func builtWatchChangesNothing() throws {
        let binary = try #require(Self.builtRV(), "build rv first: swift build --build-tests")
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-watch-gone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["watch", "claude"]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "TERM": "dumb"]
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(String(decoding: out, as: UTF8.self) == WatchModeGone.watchLine)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty, "rv watch wrote to HOME")
    }

    private static func builtRV() -> URL? {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return [
            ".build/debug/rv",
            ".build/arm64-apple-macosx/debug/rv",
            ".build/x86_64-unknown-linux-gnu/debug/rv",
            ".build/aarch64-unknown-linux-gnu/debug/rv",
        ].map { root.appendingPathComponent($0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
