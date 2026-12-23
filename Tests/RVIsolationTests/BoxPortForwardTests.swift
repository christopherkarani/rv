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
        let grants = BoxPortGrants(allowed: [8200])
        #expect(watch.observe([8200], grants: grants) == [.open(8200, browse: false)])
        #expect(watch.reserveLane([8200, 8201]) == [.close(8200)])
        #expect(watch.observe([8200, 8201], grants: BoxPortGrants()) == [])
        #expect(watch.answered(8201, yes: true) == [])
        watch.releaseLane([8200, 8201, 41000])
        #expect(watch.laneReserved.isEmpty && watch.reserved == [41000])
        #expect(watch.observe([8201], grants: BoxPortGrants()) == [.ask(8201)])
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
    }

    /// The question takes the name and port as arguments, never inside the
    /// script, and only a chosen port is ever asked about.
    @Test func theQuestionCarriesNameAndPortAsArguments() {
        let name = "app\"; do shell script \"x"
        let server = BoxPortForward.askArguments(projectName: name, port: 3000)
        #expect(server == ["-e", BoxPortForward.askScript, "--", name, "3000"])
        #expect(BoxPortForward.askScript.contains("is serving on port"))
        #expect(BoxPortForward.askScript.contains("app") == false)
    }

    /// Chris, 23 Dec 2026: interactive Claude opens a kernel-picked port at
    /// every start. Nobody is asked about one; it stays in the box, even
    /// with an old yes on record for it.
    @Test func aPortTheKernelPickedStaysInTheBoxWithNoQuestion() {
        var watch = BoxPortWatch(reserved: [])
        #expect(BoxPortForward.decide(46395, grants: BoxPortGrants(), reserved: []) == .skip(.unnamed))
        #expect(watch.observe([46395, 33591], grants: BoxPortGrants(allowed: [46395])) == [])
        #expect(watch.observe([46395, 5173], grants: BoxPortGrants()) == [.ask(5173)])
        #expect(watch.answered(5173, yes: true) == [.open(5173, browse: true)])
        #expect(watch.open == [5173])
    }

    /// A port the agent's own sign-in link named opens with no question
    /// and no browser (the person is already on the sign-in page), whether
    /// the link or the listener comes first; it closes when it goes.
    @Test func aSignInCallbackOpensWithNoQuestion() {
        var watch = BoxPortWatch(reserved: [41000])
        #expect(watch.signInLink(43705) == [])
        #expect(watch.observe([43705, 46395], grants: BoxPortGrants()) == [.open(43705, browse: false)])
        #expect(watch.open == [43705])
        #expect(watch.observe([46395], grants: BoxPortGrants()) == [])
        #expect(watch.observe([], grants: BoxPortGrants()) == [])
        #expect(watch.observe([], grants: BoxPortGrants()) == [.close(43705)])

        var later = BoxPortWatch(reserved: [41000])
        #expect(later.observe([51234], grants: BoxPortGrants()) == [])
        #expect(later.signInLink(51234) == [.open(51234, browse: false)])
        #expect(later.signInLink(51234) == [])
        // Never rv's own ports, never a port the kernel didn't pick.
        #expect(later.signInLink(41000) == [])
        #expect(later.signInLink(3000) == [])
        #expect(later.observe([3000], grants: BoxPortGrants()) == [.ask(3000)])
    }

    @Test func theCallbackPortIsReadFromTheAgentsSignInLink() {
        let claude = "Browser didn't open? Use the url below to sign in\n\nhttps://claude.ai/oauth/authorize?code=true"
            + "&client_id=9d1c&response_type=code&redirect_uri=http%3A%2F%2Flocalhost%3A46395%2Fcallback&scope=user"
        #expect(BoxSignInLink.ports(in: claude) == [46395])
        // Wrapped by the terminal, coloured, plain, or 127.0.0.1.
        let wrapped = "redirect_uri=http%3A%2F%2Floc\r\n  alhost%3A4\u{1B}[2m63\u{1B}[0m95%2Fcallback"
        #expect(BoxSignInLink.ports(in: wrapped) == [46395])
        #expect(BoxSignInLink.ports(in: "redirect_uri=http://127.0.0.1:51234/cb x redirect_uri=http://localhost:51234/") == [51234])
        // Not a loopback callback, no port, or no link at all.
        #expect(BoxSignInLink.ports(in: "redirect_uri=https%3A%2F%2Fexample.com%3A44321%2Fcb") == [])
        #expect(BoxSignInLink.ports(in: "redirect_uri=http%3A%2F%2Flocalhost%2Fcb") == [])
        #expect(BoxSignInLink.ports(in: "server at http://localhost:46395 started") == [])
        #expect(BoxSignInLink.ports(in: "redirect_uri=http%3A%2F%2Flocalhost%3A999999") == [])
    }
}
