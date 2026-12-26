/// What a box is told while its request waits for the owner. The agent
/// passes it on, so it says what the person has to do: on a Mac rv shows a
/// window, on Linux they answer at a terminal (`rv box approve`).
enum HeldRequestWords {
    #if os(Linux)
    static let answer = "Approve it with rv box approve in your own terminal"
    static let push = "waiting for your OK in rv; run rv box approve in your own terminal, then git push again"
    static let refusal =
        "this request needs a human's approval in rv (rv box approve in their own terminal); once approved, retry the identical request"
    #else
    static let answer = "Approve it in rv"
    static let push = "waiting for your OK in rv; approve it there, then git push again"
    static let refusal = "this request needs a human's approval in rv; once approved, retry the identical request"
    #endif
}
