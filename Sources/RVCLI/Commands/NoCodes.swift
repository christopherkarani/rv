/// What `rv unlock`, `rv allow-once` and `rv wait` print since the plain
/// stop (18 Dec): rv stops print no codes and nothing waits on an answer.
/// If the person meant the command, they run it themselves.
enum NoCodes {
    static let line = "rv doesn't use codes. If you meant it, run the command yourself, in your terminal."
}
