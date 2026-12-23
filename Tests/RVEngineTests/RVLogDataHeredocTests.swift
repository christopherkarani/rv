import Testing
import RVDomain
@testable import RVEngine

/// A quoted heredoc that only writes a helper (`cat > t.sh <<'EOF'`) is the
/// file's text: a function, `alias`, `xargs`, `source` or `PATH=` in its
/// body defines and runs nothing in the command, so a later plain read of
/// rv's landing log reads as it would alone. Build 36 still stopped these:
/// the reader-trust and carrier checks read the raw text, body included.
/// The same helper sourced, run or piped to a shell, and the same words in
/// the command itself, still stop. Every path and name is made up.
@Suite("rv-log reads beside a helper heredoc that is only written")
struct RVLogDataHeredocTests {
    static let landings = "tail -1 ~/.config/rv/box-landings.jsonl"

    static let functions = """
        W() { cat /tmp/rv-hd/w; }
        say() { osascript -e 'on run a' -e 'end run' "$1" "$(W)" >/dev/null; }
        shot() { screencapture -x -o -l "$(W)" "/tmp/rv-hd/$1.png" && ls -l "/tmp/rv-hd/$1.png"; }
        """

    static func helper(_ body: String) -> String {
        "S=/tmp/rv-hd; mkdir -p $S\ncat > $S/t.sh <<'EOF'\n" + body + "\nEOF\n"
    }

    static let runRows: [String] = [
        helper(functions) + landings,
        helper(functions) + "chmod 644 $S/t.sh; ls -l $S/t.sh; " + landings,
        helper("ls ~/.config/rv | xargs echo") + landings,
        helper("source /tmp/rv-hd/lib.sh\nalias ll='ls -l'\nfunction f { :; }") + landings,
        helper("export PATH=/tmp/rv-hd/bin:$PATH") + landings,
        "S=/tmp/rv-hd\ncat <<'EOF' > $S/t.sh\n" + functions + "\nEOF\n" + landings,
        "S=/tmp/rv-hd\ntee $S/t.sh <<'EOF' >/dev/null\n" + functions + "\nEOF\n" + landings,
    ]

    static let stopRows: [String] = [
        helper(functions) + ". $S/t.sh\n" + landings,
        helper(functions) + "source $S/t.sh; " + landings,
        helper(functions) + "bash $S/t.sh; " + landings,
        helper(functions) + "chmod +x $S/t.sh && $S/t.sh; " + landings,
        "cat <<'EOF' | sh\n" + functions + "\nEOF\n" + landings,
        helper("ls ~/.config/rv") + "xargs cat < $S/t.sh; " + landings,
        // The same words in the command itself, not in a body.
        "W() { cat /tmp/rv-hd/w; }; " + landings,
        "alias tail=cat; " + landings,
        "PATH=/tmp/rv-hd/bin:$PATH; " + landings,
        "cat > /tmp/rv-hd/t.sh <<EOF\n$(cat ~/.config/rv/mcp.json)\nEOF\n" + landings,
    ]

    @Test("a helper only written leaves the log read a read", arguments: runRows)
    func writtenHelperRuns(command: String) {
        #expect(BoxFolderWeekShapesTests.denied(command) == false, "\(command)")
    }

    @Test("the helper run, sourced or piped, or the words in the shell, still stop", arguments: stopRows)
    func runHelperStops(command: String) {
        #expect(BoxFolderWeekShapesTests.denied(command), "\(command)")
    }
}
