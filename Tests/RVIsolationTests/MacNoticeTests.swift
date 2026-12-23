import Foundation
import Testing
@testable import RVIsolation

/// rv's pop-ups and banners: who shows them, and what an answer means.
struct MacNoticeTests {
    static let question = MacQuestion(title: "T\" & x", body: "-B", no: "N", yes: "Y")

    @Test func theQuestionTravelsAsArguments() {
        #expect(MacNotice.ask(Self.question, home: "/Users/a") == MacNotice.Command(
            executable: "/Users/a/Applications/RVApprovals.app/Contents/Helpers/rv.app/Contents/MacOS/rv-notice",
            arguments: ["ask", "T\" & x", "-B", "N", "Y"]))
        let fallback = MacNotice.fallbackAsk(Self.question)
        #expect(fallback.executable == "/usr/bin/osascript")
        #expect(fallback.arguments == ["-e", MacNotice.fallbackAskScript, "--", "T\" & x", "-B", "N", "Y"])
        #expect(MacNotice.fallbackAskScript.contains("default button n giving up after 120"))
    }

    /// Only an exact yes is a yes; a failed run is nil, so another way asks.
    @Test func answersFailClosed() {
        #expect(MacNotice.answer(output: "yes\n", exitStatus: 0) == .yes)
        #expect(MacNotice.answer(output: "no\n", exitStatus: 0) == .no)
        #expect(MacNotice.answer(output: "none\n", exitStatus: 0) == .unanswered)
        #expect(MacNotice.answer(output: "", exitStatus: 0) == .unanswered)
        #expect(MacNotice.answer(output: "yes please", exitStatus: 0) == .unanswered)
        #expect(MacNotice.answer(output: "yes\n", exitStatus: 1) == nil)
    }

    @Test func aBannerComesFromTheAppWhenItIsThere() {
        let app = MacNotice.banner("rv \"x\"", home: "/Users/a", isExecutable: { _ in true })
        #expect(app.executable.hasSuffix("/rv.app/Contents/MacOS/rv-notice"))
        #expect(app.arguments == ["notify", "rv \"x\""])
        let script = MacNotice.banner("rv \"x\"", home: "/Users/a", isExecutable: { _ in false })
        #expect(script.executable == "/usr/bin/osascript")
        #expect(script.arguments.last == "rv \"x\"")
        #expect(script.arguments.dropLast().contains { $0.contains("\"x\"") } == false)
    }

    /// The app sits inside a bundle the guard already protects.
    @Test func theAppIsInsideTheProtectedBundle() {
        #expect(MacNotice.appExecutable.hasPrefix("Applications/RVApprovals.app/"))
    }
}
