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
    /// sign-in page waiting for the browser) is offered as a way in.
    @Test func theQuestionNamesWhatKindOfListenerItIs() {
        #expect(BoxPortForward.question(projectName: "my-app", port: 3000) == MacQuestion(
            title: "Open “my\u{2011}app” in your browser?",
            body: "A server in its box is ready at localhost:3000. rv remembers your answer for this project.",
            no: "Don’t Open", yes: "Open"))
        #expect(BoxPortForward.question(projectName: "qa\n-git\u{7f}", port: 33591) == MacQuestion(
            title: "Let your browser reach “qa\u{2011}git”?",
            body: "A program in its box is waiting at localhost:33591, usually to finish a sign-in. "
                + "rv remembers your answer for this project.",
            no: "Don’t Allow", yes: "Allow"))
        #expect(BoxPortForward.question(projectName: "a", port: 32767).yes == "Open")
        #expect(BoxPortForward.question(projectName: "a", port: 61000).yes == "Open")
        #expect(BoxPortForward.question(projectName: String(repeating: "x", count: 200), port: 3000).title.count < 120)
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
