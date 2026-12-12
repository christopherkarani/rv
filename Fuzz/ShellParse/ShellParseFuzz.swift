// libFuzzer harness: the typed shell parse (ShellSyntax) on any bytes.
// Build and run: docs/fuzzing.md. In-suite twin: ShellParseFuzzTests.
//
// Properties: the parse is total and inside its budget; every span lies in
// the input; no word has more readings than the cap; and a parse with
// complete coverage renders to a fixed point that reads back with no syntax
// or budget site.
import RVDomain

@_cdecl("LLVMFuzzerTestOneInput")
public func rvFuzzShellParse(_ data: UnsafePointer<UInt8>, _ size: Int) -> CInt {
    let command = String(decoding: UnsafeBufferPointer(start: data, count: size), as: UTF8.self)
    let count = command.utf8.count
    let result = ShellSyntax.parse(command)
    func inBounds(_ span: ShellSyntax.Span) -> Bool {
        span.utf8.lowerBound >= 0 && span.utf8.upperBound <= count
    }
    precondition(result.unresolved.allSatisfy { inBounds($0.span) }, "site outside the input")
    for command in result.script.simpleCommands {
        let spans = [command.span] + command.words.map(\.span) + command.assignments.map(\.span)
            + command.redirects.map(\.span)
        precondition(spans.allSatisfy(inBounds), "span outside the input")
        for word in command.words {
            precondition((word.readings(.bash, max: 4)?.count ?? 0) <= 4, "readings over the cap")
            precondition((word.readings(.zsh, max: 4)?.count ?? 0) <= 4, "readings over the cap")
        }
    }
    _ = result.script.topLevelCommands
    if result.coverage == .complete {
        let rendered = ShellSyntax.render(result.script)
        let again = ShellSyntax.parse(rendered)
        precondition(ShellSyntax.render(again.script) == rendered, "render is not a fixed point")
        precondition(again.unresolved.allSatisfy { $0.site != .syntax && $0.site != .limit }, "render reads back broken")
        _ = ShellSyntax.render(result.script) { word in word.staticText.map(ShellSyntax.quoted) }
    }
    return 0
}
