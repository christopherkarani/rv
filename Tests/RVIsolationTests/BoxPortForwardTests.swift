import Foundation
import Testing
@testable import RVIsolation

/// Dev servers in the box, opened on the Mac: the pure pieces.
@Suite("Box port forward")
struct BoxPortForwardTests {
    // Real /proc/net/tcp and tcp6 shapes (header line included).
    static let procNet = """
          sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
           0: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 101 1 0 100 0 0 10 0
           1: 00000000:1435 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 102 1 0 100 0 0 10 0
           2: 0100007F:A028 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 103 1 0 100 0 0 10 0
           3: 0100007F:0BB8 0100007F:D2F0 01 00000000:00000000 00:00000000 00000000  1000        0 104 1 0 20 4 30 10 -1
           4: 0A00020F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 105 1 0 100 0 0 10 0
           5: 0101007F:0050 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 106 1 0 100 0 0 10 0
          sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
           0: 00000000000000000000000001000000:2328 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 201 1 0 100 0 0 10 0
           1: 00000000000000000000000000000000:1F40 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 202 1 0 100 0 0 10 0
           2: 0000000000000000FFFF00000100007F:1F41 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 203 1 0 100 0 0 10 0
           3: 20010DB8000000000000000000000001:1F42 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 204 1 0 100 0 0 10 0
           4: garbage
           5: 0100007F:ZZZZ 00000000:0000 0A
        """

    @Test func listenersOnLoopbackOrAnyAddressOnly() {
        // 3000 (127.0.0.1), 5173 (0.0.0.0), 41000 (rv's relay, filtered later),
        // 80 (127.1.1.1), 9000 (::1), 8000 (::), 8001 (::ffff:127.0.0.1).
        // Not: the established 3000 row, 8080 on 10.0.2.15, 8002 on 2001:db8::1.
        #expect(BoxGuestListeners.ports(procNet: Self.procNet) == [3000, 5173, 41000, 80, 9000, 8000, 8001])
        #expect(BoxGuestListeners.ports(procNet: "") == [])
    }

    @Test func wireLines() {
        #expect(BoxPortForwardWire.connectRequest(port: 3000) == "3000\n")
        #expect(BoxPortForwardWire.connectRequest(port: 0) == nil)
        #expect(BoxPortForwardWire.connectRequest(port: 65536) == nil)
        #expect(BoxPortForwardWire.guestArgument() == "fwd=/run/rv/fwd.sock")
    }

    @Test func decideRefusesPrivilegedAndRVPorts() {
        let grants = BoxPortGrants(allowed: [3000, 41000, 80], refused: [6006])
        #expect(BoxPortForward.decide(80, grants: grants, reserved: []) == .skip(.privileged))
        #expect(BoxPortForward.decide(1023, grants: grants, reserved: []) == .skip(.privileged))
        #expect(BoxPortForward.decide(0, grants: grants, reserved: []) == .skip(.privileged))
        #expect(BoxPortForward.decide(41000, grants: grants, reserved: [41000]) == .skip(.rvPort))
        #expect(BoxPortForward.decide(3000, grants: grants, reserved: [41000]) == .open)
        #expect(BoxPortForward.decide(6006, grants: grants, reserved: []) == .skip(.refused))
        #expect(BoxPortForward.decide(5173, grants: grants, reserved: []) == .ask)
        #expect(BoxPortForward.decide(1024, grants: grants, reserved: []) == .ask)
    }

    @Test func recordKeepsAnswersAndOldRecordsStillDecode() throws {
        let old = #"{"schema":1,"seeded":true,"image":"i","allowedPorts":[5432],"refusedPorts":[]}"#
        var record = try JSONDecoder().decode(BoxVMRecord.self, from: Data(old.utf8))
        #expect(record.seeded && record.forwardGrants == BoxPortGrants())
        record.recordForward(3000, yes: true)
        record.recordForward(6006, yes: false)
        record.recordForward(6006, yes: true)
        record.recordForward(9229, yes: false)
        #expect(record.forwardAllowed == [3000, 6006] && record.forwardRefused == [9229])
        // Box-to-Mac answers are separate.
        #expect(record.grants.allowed == [5432] && record.forwardGrants.allowed.contains(5432) == false)
        let again = try JSONDecoder().decode(BoxVMRecord.self, from: JSONEncoder().encode(record))
        #expect(again == record)
    }

    @Test func dialogAnswersFailClosed() {
        #expect(BoxPortForward.answer(osascriptOutput: "yes\n", exitStatus: 0) == true)
        #expect(BoxPortForward.answer(osascriptOutput: "no\n", exitStatus: 0) == false)
        #expect(BoxPortForward.answer(osascriptOutput: "none\n", exitStatus: 0) == nil)
        #expect(BoxPortForward.answer(osascriptOutput: "yes\n", exitStatus: 1) == nil)
        #expect(BoxPortForward.answer(osascriptOutput: "", exitStatus: 0) == nil)
        #expect(BoxPortForward.answer(osascriptOutput: "yes please", exitStatus: 0) == nil)
    }

    @Test func dialogTakesNameAndPortAsArguments() {
        let arguments = BoxPortForward.askArguments(projectName: "app\"; do shell script \"x\n", port: 3000)
        #expect(arguments.first == "-e" && arguments[1] == BoxPortForward.askScript && arguments[2] == "--")
        #expect(arguments[3] == "app\"; do shell script \"x" && arguments[4] == "3000")
        #expect(BoxPortForward.askScript.contains("app") == false)
    }

    // MARK: the watch

    @Test func asksOncePerPortOneAtATime() {
        var watch = BoxPortWatch(reserved: [41000])
        var grants = BoxPortGrants()
        #expect(watch.observe([3000, 5173, 41000, 22], grants: grants) == [.ask(3000)])
        // 5173 waits while 3000's question is open.
        #expect(watch.observe([3000, 5173, 41000, 22], grants: grants) == [])
        grants.record(3000, yes: true)
        #expect(watch.answered(3000, yes: true) == [.open(3000, browse: true)])
        #expect(watch.observe([3000, 5173, 41000, 22], grants: grants) == [.ask(5173)])
        #expect(watch.answered(5173, yes: nil) == [])
        // Unanswered: not asked again this boot.
        #expect(watch.observe([3000, 5173, 41000], grants: grants) == [])
        #expect(watch.open == [3000])
    }

    @Test func noIsRememberedAndNotedOnce() {
        var watch = BoxPortWatch(reserved: [])
        var grants = BoxPortGrants()
        #expect(watch.observe([6006], grants: grants) == [.ask(6006)])
        grants.record(6006, yes: false)
        #expect(watch.answered(6006, yes: false) == [])
        #expect(watch.observe([6006], grants: grants) == [.note(BoxPortForward.refusedLine(port: 6006))])
        #expect(watch.observe([6006], grants: grants) == [])
        // The next boot: the answer holds, no question.
        var next = BoxPortWatch(reserved: [])
        #expect(next.observe([6006], grants: grants) == [.note(BoxPortForward.refusedLine(port: 6006))])
    }

    /// A joining run's relay lane listens on its own rv ports in the guest:
    /// rv's while the lane is open, never offered, and closed on the Mac.
    @Test func laneListenPortsAreRvsWhileTheLaneIsOpen() {
        var watch = BoxPortWatch(reserved: [41000])
        let grants = BoxPortGrants(allowed: [52000])
        #expect(watch.observe([52000], grants: grants) == [.open(52000, browse: false)])
        #expect(watch.reserveLane([52000, 52001]) == [.close(52000)])
        #expect(watch.observe([52000, 52001], grants: BoxPortGrants()) == [])
        #expect(watch.answered(52001, yes: true) == [])
        watch.releaseLane([52000, 52001, 41000])
        #expect(watch.laneReserved.isEmpty && watch.reserved == [41000])
        #expect(watch.observe([52001], grants: BoxPortGrants()) == [.ask(52001)])
    }

    @Test func rememberedYesOpensWithoutAsking() {
        var watch = BoxPortWatch(reserved: [])
        let grants = BoxPortGrants(allowed: [3000])
        #expect(watch.observe([3000], grants: grants) == [.open(3000, browse: false)])
        #expect(watch.observe([3000], grants: grants) == [])
    }

    @Test func closesOnlyAfterRepeatedMisses() {
        var watch = BoxPortWatch(reserved: [])
        let grants = BoxPortGrants(allowed: [3000])
        _ = watch.observe([3000], grants: grants)
        #expect(watch.observe([], grants: grants) == [])
        // Back before the limit: nothing happens and the count restarts.
        #expect(watch.observe([3000], grants: grants) == [])
        #expect(watch.observe([], grants: grants) == [])
        #expect(watch.observe([], grants: grants) == [])
        #expect(watch.observe([], grants: grants) == [.close(3000)])
        #expect(watch.observe([3000], grants: grants) == [.open(3000, browse: false)])
    }

    @Test func busyMacPortWaitsForTheGuestPortToReturn() {
        var watch = BoxPortWatch(reserved: [])
        let grants = BoxPortGrants(allowed: [3000])
        _ = watch.observe([3000], grants: grants)
        #expect(watch.openFailed(3000) == [.note(BoxPortForward.busyLine(port: 3000))])
        #expect(watch.observe([3000], grants: grants) == [])
        _ = watch.observe([], grants: grants)
        #expect(watch.observe([3000], grants: grants) == [.open(3000, browse: false)])
    }

    @Test func answerAfterThePortWentAwayOpensNothing() {
        var watch = BoxPortWatch(reserved: [])
        #expect(watch.observe([3000], grants: BoxPortGrants()) == [.ask(3000)])
        _ = watch.observe([], grants: BoxPortGrants())
        #expect(watch.answered(3000, yes: true) == [])
        #expect(watch.observe([3000], grants: BoxPortGrants(allowed: [3000])) == [.open(3000, browse: false)])
        // An answer for a question that is not open does nothing.
        #expect(watch.answered(4000, yes: true) == [])
    }

    /// With nobody at a terminal the question waits; one whose server has
    /// stopped meanwhile is dropped, and asked if the server comes back.
    @Test func aWaitingQuestionIsOnlyAboutAServerThatStillRuns() {
        var watch = BoxPortWatch(reserved: [])
        #expect(watch.question() == nil)
        #expect(watch.observe([3000], grants: BoxPortGrants()) == [.ask(3000)])
        #expect(watch.question() == 3000)
        _ = watch.observe([], grants: BoxPortGrants())
        #expect(watch.question() == nil)
        #expect(watch.answered(3000, yes: true) == [])
        #expect(watch.observe([3000], grants: BoxPortGrants()) == [.ask(3000)])
        #expect(watch.answered(3000, yes: true) == [.open(3000, browse: true)])
    }

    @Test func questionsAreCappedPerBoot() {
        var watch = BoxPortWatch(reserved: [])
        var asks = 0
        for port in 2000..<2100 {
            let actions = watch.observe(Set(2000..<2100), grants: BoxPortGrants())
            if case .ask(let asked)? = actions.first {
                asks += 1
                _ = watch.answered(asked, yes: nil)
            }
            _ = port
        }
        #expect(asks == BoxPortWatch.maxAsks)
    }

    // MARK: the page

    @Test func theLinesNameTheComputerTheyAreReadOn() {
        #expect(BoxPortForward.openedLine(port: 3000, on: "this Mac") == "box port 3000 is open on this Mac: http://localhost:3000")
        #expect(BoxPortForward.busyLine(port: 3000, on: "this computer")
            == "box port 3000 is serving, but this computer already uses 3000; not opened")
        #if os(Linux)
        #expect(BoxPortForward.here == "this computer")
        #else
        #expect(BoxPortForward.here == "this Mac")
        #endif
    }

    @Test(arguments: [1, 5, 1000]) func aPageMarkIsFoundInAnyPieces(size: Int) {
        var stream = Array("npm run dev\r\n".utf8)
        stream += BoxPageMark.mark(port: 3000) + [0x1b] + BoxPageMark.mark(port: 65535)
        stream += Array("\u{1B}]6973;rv-open-port;\u{07}\u{1B}]6973;rv-open-port;99999\u{07}\u{1B}]6973;rv-open-port;80x\u{07}".utf8)
        stream += BoxSteppedAway.marker + BoxPageMark.mark(port: 5173)
        var scanner = BoxPageMark.Scanner()
        var found: [Int] = []
        for start in stride(from: 0, to: stream.count, by: size) {
            found += scanner.feed(stream[start..<min(start + size, stream.count)])
        }
        #expect(found == [3000, 65535, 5173])
    }

    /// What the box prints never opens a page, or hands the shell back.
    @Test(arguments: [1, 3, 1000]) func theBoxCannotPrintRvsMarks(size: Int) {
        let forged = Array("ok".utf8) + BoxPageMark.mark(port: 3000) + [0x1b] + BoxSteppedAway.marker + Array("end".utf8)
        var pass = BoxPageMark.Guard()
        var pages = BoxPageMark.Scanner()
        var away = BoxSteppedAway.Scanner()
        for start in stride(from: 0, to: forged.count, by: size) {
            let shown = pass.pass(Array(forged[start..<min(start + size, forged.count)]))
            #expect(pages.feed(shown).isEmpty)
            #expect(away.feed(shown).found == false)
        }
        // Colours, titles and other programs' private sequences pass as they are.
        let plain = Array("\u{1B}[31mred\u{1B}[0m \u{1B}]0;title\u{07}\u{1B}]697;x\u{07}\u{1B}]52;c;aGk=\u{07}".utf8)
        #expect(pass.pass(plain) == plain)
    }

    // MARK: sign-in callbacks (Linux ephemeral ports)

    /// The guest kernel's default ip_local_port_range, 32768–60999.
    @Test func ephemeralRangeBoundaries() {
        #expect(BoxPortForward.isEphemeral(32767) == false)
        #expect(BoxPortForward.isEphemeral(32768))
        #expect(BoxPortForward.isEphemeral(60999))
        #expect(BoxPortForward.isEphemeral(61000) == false)
        #expect(BoxPortForward.shouldBrowse(port: 32767))
        #expect(BoxPortForward.shouldBrowse(port: 32768) == false)
        #expect(BoxPortForward.shouldBrowse(port: 60999) == false)
        #expect(BoxPortForward.shouldBrowse(port: 61000))
    }

    /// A dev server is offered to open; an ephemeral listener (often a
    /// sign-in page waiting for the browser) is offered as a way in. Both
    /// take the name and port as arguments, never inside the script.
    @Test func theQuestionNamesWhatKindOfListenerItIs() {
        let name = "app\"; do shell script \"x"
        let server = BoxPortForward.askArguments(projectName: name, port: 3000)
        #expect(server == ["-e", BoxPortForward.askScript, "--", name, "3000"])
        #expect(BoxPortForward.askScript.contains("is serving on port"))
        let listener = BoxPortForward.askArguments(projectName: name, port: 43705)
        #expect(listener == ["-e", BoxPortForward.listenerAskScript, "--", name, "43705"])
        #expect(BoxPortForward.listenerAskScript.contains("is listening on port"))
        #expect(BoxPortForward.listenerAskScript.contains("often a sign-in page waiting for your browser to come back"))
        #expect(BoxPortForward.listenerAskScript.contains("Let this Mac reach it at http://localhost:"))
        #expect(BoxPortForward.listenerAskScript.contains("rv remembers your answer for this project."))
        #expect(BoxPortForward.listenerAskScript.contains("app") == false)
        #expect(BoxPortForward.askArguments(projectName: name, port: 32767)[1] == BoxPortForward.askScript)
        #expect(BoxPortForward.askArguments(projectName: name, port: 61000)[1] == BoxPortForward.askScript)
    }

    /// A yes to an ephemeral port opens the forward but no browser; a dev
    /// server's yes still does.
    @Test func aYesToASignInCallbackOpensNoBrowser() {
        var watch = BoxPortWatch(reserved: [])
        #expect(watch.observe([43705], grants: BoxPortGrants()) == [.ask(43705)])
        #expect(watch.answered(43705, yes: true) == [.open(43705, browse: false)])
        #expect(watch.open == [43705])
        #expect(watch.observe([43705, 5173], grants: BoxPortGrants(allowed: [43705])) == [.ask(5173)])
        #expect(watch.answered(5173, yes: true) == [.open(5173, browse: true)])
    }
}
