/// Where the stage-1 shell parse (ShellSyntax, shadow mode) and today's
/// matcher disagree, keyed like the corpus ("<file>#<id>") or like the
/// metamorphic findings. Each entry is a difference that was looked at and
/// belongs to a later stage of the parser migration, not an accepted
/// behaviour. The shadow suite fails on any new difference, so an entry here
/// is the only way a disagreement can stand, and each must say why.
enum ShellParseKnownDifferences {
    /// Plain corpus commands whose parsed words differ from
    /// `ShellPipeline.tokenize`.
    static let plainWords: Set<String> = [
        // Tokens are runs between blanks, so `|` stays glued to a word that
        // ends in a closing quote (`"a"|xargs` is one token); the parse
        // splits the pipe as bash does. S2 (segments from the parse)
        // removes it.
        "door-bypass.json#db.deny.r9-ls-quoted-pipe-xargs",
    ]

    /// Corpus allow rows the shadow verdict would move off allow.
    static let allowRowFlips: Set<String> = []

    /// Metamorphic rewrites of allow rows the shadow verdict would deny.
    static let rewrittenAllowDenies = ShellRewriteFalseStops.keys

    /// Corpus allow rows the door itself moves off allow since S1 judges
    /// resolved spellings too (`DoorBypassCorpusTests`).
    static let doorAllowRowFlips: Set<String> = [
        // Brace expansion gives `cp f f.bak`, a copy with a relative
        // destination. The corpus door has no working directory, so an
        // unresolved destination denies (fail closed), exactly as plain
        // `cp f f.bak` does there; the legacy matcher read `f{,.bak}` as one
        // operand and saw no destination at all. With a working directory,
        // as in a session, the copy is allowed:
        // `DoorBypassCorpusTests.braceCopyAllowsWithAWorkingDirectory`.
        "door-bypass.json#db.sp.allow-r4-02",
    ]
}
