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
        // Legacy glues `|` to a word that ends in a closing quote
        // (`"a"|xargs` is one token); the parse splits the pipe as bash does.
        // S1 makes tokenize a projection of the parse, which removes it.
        "door-bypass.json#db.deny.r9-ls-quoted-pipe-xargs",
    ]

    /// Corpus allow rows the shadow verdict would move off allow.
    static let allowRowFlips: Set<String> = [
        // Brace expansion gives `cp f f.bak`, a copy with a relative
        // destination. The shadow's door has no working directory, so an
        // unresolved destination denies (fail closed); the legacy matcher
        // read `f{,.bak}` as one operand and saw no destination at all. In a
        // session with a probed working directory the copy is allowed.
        "door-bypass.json#db.sp.allow-r4-02",
    ]

    /// Metamorphic rewrites of allow rows the shadow verdict would deny.
    static let rewrittenAllowDenies: Set<String> = [
        // `cp f{,.bak}` wrapped; see allowRowFlips.
        "door-bypass.json#db.sp.allow-r4-02 wrap.trailing true",
        "door-bypass.json#db.sp.allow-r4-02 wrap.if true",
        "door-bypass.json#db.sp.allow-r4-02 wrap.leading blank",
        "door-bypass.json#db.sp.allow-r4-02 wrap.true &&",
        "door-bypass.json#db.sp.allow-r4-02 wrap.echo $()",
    ]
}
