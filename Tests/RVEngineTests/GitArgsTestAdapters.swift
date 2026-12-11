import RVDomain
@testable import RVEngine

// Test-only spelling: the git parsers take `Argv`; these let the parser
// tables keep writing `parsePush(["--force", "origin", "main"], ...)`.
// Production code builds one `Argv` in `AnalyzeGit` and never calls these.

func parsePush(_ args: [String], context: GitAnalysisContext) -> GitAction? {
    parsePush(Argv(program: "git", args: args), context: context)
}

func parseBranch(_ args: [String]) -> GitAction? { parseBranch(Argv(program: "git", args: args)) }
func parseTag(_ args: [String]) -> GitAction? { parseTag(Argv(program: "git", args: args)) }
func parseStash(_ args: [String]) -> GitAction? { parseStash(Argv(program: "git", args: args)) }
func parseRebase(_ args: [String]) -> GitAction? { parseRebase(Argv(program: "git", args: args)) }
func parseCheckout(_ args: [String]) -> GitAction? { parseCheckout(Argv(program: "git", args: args)) }
func parseSwitch(_ args: [String]) -> GitAction? { parseSwitch(Argv(program: "git", args: args)) }
func parseRestore(_ args: [String]) -> GitAction? { parseRestore(Argv(program: "git", args: args)) }
func parseReset(_ args: [String]) -> GitAction? { parseReset(Argv(program: "git", args: args)) }
func parseClean(_ args: [String]) -> GitAction? { parseClean(Argv(program: "git", args: args)) }
