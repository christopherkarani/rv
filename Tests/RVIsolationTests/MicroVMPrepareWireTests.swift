import Foundation
import Testing
@testable import RVIsolation

/// The progress lines `rv-microvm prepare` writes for `rv claude`, and the
/// pieces of its resumable download that are pure.
@Suite("micro-VM prepare wire")
struct MicroVMPrepareWireTests {
    static let events: [MicroVMPrepareEvent] = [
        .downloading(.image, done: 312_000_000, total: 1_010_000_000),
        .downloading(.kernel, done: 0, total: 0),
        .retrying(.image, attempt: 2, limit: 8, done: 5, total: 9),
        .unpacking(.initfs),
        .layers(done: 9, total: 15),
        .waiting,
        .failed(.network, done: 656_000_000, total: 1_010_000_000),
        .failed(.disk, done: 0, total: 0),
        .ready,
    ]

    @Test(arguments: events)
    func everyEventReadsBackAsItself(_ event: MicroVMPrepareEvent) {
        #expect(event.line.hasPrefix(MicroVMPrepareEvent.prefix))
        #expect(event.line.contains("\n") == false)
        #expect(MicroVMPrepareEvent(line: event.line) == event)
    }

    @Test func otherLinesAreNotEvents() {
        #expect(MicroVMPrepareEvent(line: "rv-microvm: pulling ghcr.io/x@sha256:abc") == nil)
        #expect(MicroVMPrepareEvent(line: "rv-prepare 1 downloading image twelve 3") == nil)
        #expect(MicroVMPrepareEvent(line: "rv-prepare 1 downloading floppy 1 2") == nil)
        #expect(MicroVMPrepareEvent(line: "rv-prepare 2 ready") == nil)
        #expect(MicroVMPrepareEvent(line: "rv-prepare 1 layers 16 15") == nil)
        #expect(MicroVMPrepareEvent(line: "") == nil)
    }

    @Test func retriesWaitLongerEachTimeUpToTheCap() {
        let retry = MicroVMDownloadRetry.standard
        #expect(retry.limit == 8)
        #expect((1...8).map { retry.delay(beforeAttempt: $0) } == [0, 1, 2, 4, 8, 16, 30, 30])
    }

    @Test func aResumeAsksForTheBytesNotYetHere() {
        #expect(microVMResumeRange(have: 0) == nil)
        #expect(microVMResumeRange(have: 656_000_000) == "bytes=656000000-")
    }

    @Test func aRegistryChallengeReadsItsRealmServiceAndScope() {
        let header = #"Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:christopherkarani/rv-agent:pull""#
        #expect(MicroVMBearerChallenge(header: header) == MicroVMBearerChallenge(
            realm: "https://ghcr.io/token", service: "ghcr.io", scope: "repository:christopherkarani/rv-agent:pull"))
        #expect(MicroVMBearerChallenge(header: #"bearer realm="https://auth.docker.io/token", service=registry.docker.io"#)
            == MicroVMBearerChallenge(realm: "https://auth.docker.io/token", service: "registry.docker.io"))
    }

    @Test func aChallengeWithoutAnHTTPSRealmIsRefused() {
        #expect(MicroVMBearerChallenge(header: #"Bearer realm="http://ghcr.io/token""#) == nil)
        #expect(MicroVMBearerChallenge(header: #"Basic realm="https://ghcr.io""#) == nil)
        #expect(MicroVMBearerChallenge(header: #"Bearer realm="https://ghcr.io"#) == nil)
        #expect(MicroVMBearerChallenge(header: "Bearer service=ghcr.io") == nil)
    }
}

/// The box helper's own lines before the agent draws (N04).
@Suite("box start notes")
struct BoxStartNotesTests {
    @Test func helperLinesBeforeTheAgentAreTakenOut() {
        var notes = BoxStartNotes()
        let first = notes.take(Data("rv-microvm: first start: copying /Users/c/rv_test into its box (once)\r\n".utf8))
        #expect(first.notes == ["first start: copying /Users/c/rv_test into its box (once)"])
        #expect(first.output.isEmpty)
        #expect(notes.passing == false)
        let agent = notes.take(Data("\u{1B}[?25l╭ Claude Code".utf8))
        #expect(agent.notes.isEmpty)
        #expect(String(decoding: agent.output, as: UTF8.self) == "\u{1B}[?25l╭ Claude Code")
        #expect(notes.passing)
        // Afterwards a helper line is the stream's, untouched.
        let later = notes.take(Data("rv-microvm: detached\r\n".utf8))
        #expect(later.notes.isEmpty)
        #expect(String(decoding: later.output, as: UTF8.self) == "rv-microvm: detached\r\n")
    }

    @Test func theBranchOfAJoiningAgentIsTakenOutToo() {
        let joined = BoxSeatLines.joined(branch: "rv/shell-1")
        for cut in 0...joined.utf8.count {
            var notes = BoxStartNotes()
            let bytes = Array(joined.utf8)
            let first = notes.take(Data(bytes[..<cut]))
            #expect(first.notes.isEmpty && first.output.isEmpty)
            let rest = notes.take(Data(bytes[cut...] + "\r\nrv-microvm: agent starting\r\nready\r\n".utf8))
            #expect(rest.notes == [joined, BoxSeatLines.agentStarting])
            #expect(BoxSeatLines.joinedBranch(rest.notes[0]) == "rv/shell-1")
            #expect(String(decoding: rest.output, as: UTF8.self) == "ready\r\n")
        }
        // An agent's own words that only begin the same way are its own.
        // Once it has started they don't even wait, nor does a blank line.
        for own in ["join", "\r\nhello\r\n"] {
            var started = BoxStartNotes()
            #expect(started.take(Data("\r\nrv-microvm: agent starting\r\n\(own)".utf8)).output == Data(own.utf8))
        }
        for own in ["joined · worktree of mine\n", "joined the call\n", "join"] {
            var notes = BoxStartNotes()
            let taken = notes.take(Data(own.utf8))
            #expect(taken.notes.isEmpty)
            #expect(String(decoding: taken.output + notes.flush(), as: UTF8.self) == own)
        }
    }

    @Test func aLineSplitAcrossReadsWaitsForItsEnd() {
        var notes = BoxStartNotes()
        let start = notes.take(Data("rv-mic".utf8))
        #expect(start.notes.isEmpty && start.output.isEmpty)
        #expect(notes.take(Data("rovm: Mac ports already in use".utf8)).notes.isEmpty)
        let rest = notes.take(Data(", not published: 3000\nhello".utf8))
        #expect(rest.notes == ["Mac ports already in use, not published: 3000"])
        #expect(String(decoding: rest.output, as: UTF8.self) == "hello")
    }

    @Test func outputThatIsNotAHelperLinePassesAtOnce() {
        var notes = BoxStartNotes()
        let taken = notes.take(Data("rv-mixed up".utf8))
        #expect(taken.notes.isEmpty)
        #expect(String(decoding: taken.output, as: UTF8.self) == "rv-mixed up")
        #expect(notes.passing)
    }

    @Test func whatIsHeldAtTheEndStillGoesOut() {
        var notes = BoxStartNotes()
        _ = notes.take(Data("rv-microvm: the box holder closed".utf8))
        #expect(String(decoding: notes.flush(), as: UTF8.self) == "rv-microvm: the box holder closed")
    }

    @Test func aFirstStartCopyTurnsTheSpinnersWords() {
        #expect(BoxStartNoteWords.said("first start: copying /Users/c/rv_test into its box (once)")
            == .spinner("Copying rv_test into its box (only the first time)"))
        #expect(BoxStartNoteWords.said("Mac ports already in use, not published: 3000")
            == .line("Mac ports already in use, not published: 3000"))
        #expect(BoxStartNoteWords.said("the box holder closed the connection")
            == .line("The box holder closed the connection"))
    }
}
