import Foundation
import RVService
import Testing

/// Asking a program the person installed (`HookProver.ask`). The deadlines
/// are long because a program can wait half a minute for a core beside the
/// other suites on a small runner.
@Suite("Program question")
struct ProgramQuestionTests {
    private func ask(_ script: String, input: String = "", seconds: Int64 = 180, until answer: String? = nil) -> HookProver.Run {
        HookProver.ask(
            ProgramQuestion(
                argv: ["/bin/sh", "-c", script], input: input,
                answered: answer.map { word in { @Sendable text in text.contains(word) } }),
            environment: ["PATH": "/usr/bin:/bin", "WORD": "kept"], deadline: .now + .seconds(seconds))
    }

    @Test func theAnswerErrorsAndExitCodeComeBack() {
        let run = ask("read -r line; echo \"$line $WORD\"; echo oops >&2; exit 3", input: "hello\n")
        #expect(run == HookProver.Run(stdout: "hello kept\n", stderr: "oops\n", end: .exited(3)))
    }

    /// `codex app-server` stops at end of input and drops what it has not
    /// answered: `read` fails once input ends, and `ended` then keeps the
    /// answer back.
    @Test func inputStaysOpenUntilTheAnswerIsThere() {
        let server = """
            read -r line; dir=$(mktemp -d)
            (sleep 0.3; [ -e "$dir/ended" ] || echo answer) &
            read -r more; : > "$dir/ended"; wait; rm -rf "$dir"; echo closed
            """
        let held = ask(server, input: "question\n", until: "answer")
        #expect(held == HookProver.Run(stdout: "answer\nclosed\n", end: .exited(0)))
        #expect(ask("read -r line; read -r more; echo closed", input: "question\n").stdout == "closed\n")
    }

    /// rv's worker threads block signals on Linux. A program that inherited
    /// that would never return from `wait`.
    @Test func aBlockedSignalIsNotPassedOn() {
        var blocked = sigset_t(), before = sigset_t()
        sigemptyset(&blocked)
        sigaddset(&blocked, SIGCHLD)
        pthread_sigmask(SIG_BLOCK, &blocked, &before)
        defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
        let run = ask("(sleep 0.3; echo child) & wait; echo parent")
        #expect(run == HookProver.Run(stdout: "child\nparent\n", end: .exited(0)))
    }

    /// What it printed before that is not an answer, so it is not kept.
    @Test func aProgramThatNeverAnswersIsKilledAtTheDeadline() {
        let started = ContinuousClock.now
        let run = ask("echo started; sleep 600", seconds: 1, until: "answer")
        #expect(run == HookProver.Run(end: .timedOut))
        #expect(ContinuousClock.now - started < .seconds(300))
        #expect(HookProver.ask(
            ProgramQuestion(argv: ["/no/such/program"]), environment: [:], deadline: .now + .seconds(1)).end != .exited(0))
    }
}
