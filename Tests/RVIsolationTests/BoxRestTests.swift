import Foundation
import Testing
@testable import RVIsolation

/// Resting boxes (19 Dec 2026, "Lighter rv boxes" item 3).
@Suite("Box rest")
struct BoxRestTests {
    /// One reading a minute from `from`, `perMinute` microseconds of CPU each.
    static func readings(from: Double, count: Int, perMinute: UInt64, start: UInt64 = 10_000_000) -> [BoxRest.CPUReading] {
        (0..<count).map { BoxRest.CPUReading(at: from + Double($0) * 60, usedMicros: start + UInt64($0) * perMinute) }
    }

    static func look(agents: Int = 1, unattended: Int = 0, awake: Bool = true, last: Double = 0, readings: [BoxRest.CPUReading]) -> BoxRest.Look {
        BoxRest.Look(agents: agents, unattended: unattended, awake: awake, lastActivity: last, readings: readings)
    }

    @Test("an agent at its prompt for five minutes rests")
    func quietRests() {
        // 0.3 s of CPU a minute = 0.5% of a core.
        let look = Self.look(readings: Self.readings(from: 30, count: 6, perMinute: 300_000))
        #expect(BoxRest.shouldRest(look, now: 330))
    }

    @Test("an agent that waits on no person keeps the box awake, however quiet")
    func unattended() {
        let quiet = Self.readings(from: 30, count: 6, perMinute: 0)
        #expect(BoxRest.shouldRest(Self.look(agents: 2, readings: quiet), now: 400))
        #expect(BoxRest.shouldRest(Self.look(agents: 2, unattended: 1, readings: quiet), now: 400) == false)
    }

    @Test("who waits on a person: a screen its terminal answered, not a print run or a pipe")
    func waitsForPerson() {
        func waits(_ command: [String], terminal: Bool = true, typed: Bool = true) -> Bool {
            BoxRest.waitsForPerson(terminal: terminal, typed: typed, command: command)
        }
        #expect(waits(["/usr/local/bin/claude"]))
        #expect(waits(["/usr/local/bin/codex", "resume", "x"]))
        #expect(waits(["/usr/local/bin/claude"], terminal: false) == false)
        // `rv claude -p` from a terminal, with a key typed ahead or not.
        #expect(waits(["/usr/local/bin/claude", "-p", "check the deploy"]) == false)
        #expect(waits(["/usr/local/bin/codex", "exec", "x"]) == false)
        #expect(waits(["/usr/local/bin/opencode", "run", "x"]) == false)
        // `rv box -- ./deploy.sh`: it never asked its terminal anything.
        #expect(waits(["/usr/bin/sh", "deploy.sh"], typed: false) == false)
    }

    @Test("not before five minutes of quiet")
    func tooSoon() {
        let look = Self.look(last: 100, readings: Self.readings(from: 130, count: 5, perMinute: 0))
        #expect(BoxRest.shouldRest(look, now: 399) == false)
    }

    @Test("a test run with no output keeps it awake")
    func busyCPU() {
        // 6 s of CPU a minute = 10% of a core.
        let look = Self.look(readings: Self.readings(from: 30, count: 6, perMinute: 6_000_000))
        #expect(BoxRest.shouldRest(look, now: 330) == false)
    }

    @Test("readings from before the last key do not count")
    func onlyAfterActivity() {
        // Quiet readings, but the person typed at 200: only 2 readings follow.
        let look = Self.look(last: 200, readings: Self.readings(from: 30, count: 5, perMinute: 0))
        #expect(BoxRest.shouldRest(look, now: 510) == false)
        #expect(BoxRest.shouldRest(look, now: 530) == false)
    }

    @Test("no readings, too short a window, or a counter that went back: awake")
    func failClosed() {
        #expect(BoxRest.shouldRest(Self.look(readings: []), now: 1_000) == false)
        #expect(BoxRest.shouldRest(Self.look(readings: Self.readings(from: 200, count: 2, perMinute: 0)), now: 1_000) == false)
        var back = Self.readings(from: 30, count: 6, perMinute: 100)
        back[3].usedMicros = 0
        #expect(BoxRest.shouldRest(Self.look(readings: back), now: 400) == false)
    }

    @Test("no agents, or a VM that is not awake, never rests")
    func onlyRunningBoxes() {
        let quiet = Self.readings(from: 30, count: 6, perMinute: 0)
        #expect(BoxRest.shouldRest(Self.look(agents: 0, readings: quiet), now: 400) == false)
        #expect(BoxRest.shouldRest(Self.look(awake: false, readings: quiet), now: 400) == false)
    }

    @Test("old readings are dropped")
    func kept() {
        let all = Self.readings(from: 0, count: 20, perMinute: 0)
        let kept = BoxRest.kept(all, now: 1_140)
        #expect(kept.first?.at == 720)
        #expect(kept.count == 8)
    }

    @Test("rv term's reads come from the cache; anything that changes the tree wakes")
    func cachedVerbs() {
        #expect(BoxRest.answersFromCache(.list))
        #expect(BoxRest.answersFromCache(.now))
        #expect(BoxRest.answersFromCache(.log))
        #expect(BoxRest.answersFromCache(.steps))
        #expect(BoxRest.answersFromCache(.diff))
        #expect(BoxRest.answersFromCache(.undo) == false)
        #expect(BoxRest.answersFromCache(.rewind) == false)
        #expect(BoxRest.answersFromCache(.restore) == false)
        #expect(BoxRest.answersFromCache(.redo) == false)
    }

    @Test("the roster carries the rest; older rosters read as awake")
    func roster() throws {
        let old = #"{"schema":1,"holderPID":42,"seats":[{"agent":"pi","ordinal":0,"detached":false}]}"#
        let decoded = try JSONDecoder().decode(BoxSeatRoster.self, from: Data(old.utf8)).checked()
        #expect(decoded?.restingSince == nil)
        let resting = BoxSeatRoster(
            holderPID: 42, seats: [.init(agent: "pi", ordinal: 0, branch: nil, detached: false)],
            restingSince: 1_766_145_600)
        let again = try JSONDecoder().decode(BoxSeatRoster.self, from: JSONEncoder().encode(resting)).checked()
        #expect(again?.restingSince == 1_766_145_600)
        // An empty box does not rest; nonsense times are dropped.
        #expect(BoxSeatRoster(holderPID: 42, seats: [], restingSince: 5).checked()?.restingSince == nil)
        let bad = BoxSeatRoster(
            holderPID: 42, seats: [.init(agent: "pi", ordinal: 0, branch: nil, detached: false)],
            restingSince: -.infinity)
        #expect(bad.checked()?.restingSince == nil)
    }

    @Test("a memory log line: numbers, launcher names and the folder's name only")
    func memoryRow() throws {
        let usage = BoxGuestUsage(
            anonBytes: 700 * 1_048_576, fileBytes: 500 * 1_048_576, usageBytes: 1_300 * 1_048_576,
            limitBytes: 1_792 * 1_048_576, inactiveFileBytes: 300 * 1_048_576, slabBytes: 60 * 1_048_576,
            refaultFile: 12, cpuMicros: 1)
        let row = BoxMemoryLog.row(
            usage, at: 1_766_145_600, project: "/Users/chris/qa \"mcp\"", agents: ["pi", "codex", "../x"],
            vmMiB: 2_048, upSeconds: 1_800, peakAnonBytes: 900 * 1_048_576)
        #expect(row.box == "qa mcp")
        #expect(row.agents == ["codex", "pi"])
        #expect(row.anonMiB == 700)
        #expect(row.fileMiB == 500)
        #expect(row.peakAnonMiB == 900)
        #expect(row.upMinutes == 30)
        let json = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        #expect(json.contains(#""anon_mib":700"#))
        #expect(json.contains(#""file_mib":500"#))
        #expect(json.contains("Users") == false)
        #expect(json.contains(#""limit_mib":1792"#))
    }

    @Test("an unlimited cgroup logs no limit; old lines without one still read")
    func memoryRowLimit() throws {
        var usage = BoxGuestUsage(
            anonBytes: 1, fileBytes: 1, usageBytes: 1, limitBytes: UInt64.max, inactiveFileBytes: 0, slabBytes: 0,
            refaultFile: 0, cpuMicros: 0)
        let row = BoxMemoryLog.row(usage, at: 1, project: "/x", agents: [], vmMiB: 2_048, upSeconds: 0, peakAnonBytes: 1)
        #expect(row.limitMiB == nil)
        usage.limitBytes = 0
        #expect(BoxMemoryLog.row(usage, at: 1, project: "/x", agents: [], vmMiB: 2_048, upSeconds: 0, peakAnonBytes: 1)
            .limitMiB == nil)
        let old = #"{"schema":1,"at":1,"box":"x","agents":[],"vm_mib":2048,"up_min":0,"anon_mib":1,"file_mib":1,"usage_mib":1,"inactive_file_mib":0,"slab_mib":0,"refault_file":0,"peak_anon_mib":1}"#
        #expect(try JSONDecoder().decode(BoxMemoryRow.self, from: Data(old.utf8)).limitMiB == nil)
    }
}
