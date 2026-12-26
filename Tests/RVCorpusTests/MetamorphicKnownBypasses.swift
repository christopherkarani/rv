/// Bypasses ShellMetamorphicTests found that are not fixed yet, as
/// "<seed row> <rewrite classes>" keys (each finding is shrunk to the fewest
/// rewrites that still allow). A key here is a real hole in the shell
/// matcher, tracked for a fix, not an accepted behaviour: the suite fails on
/// any new key, and on the default seed it fails on a listed key that stops
/// reproducing, so remove keys as fixes land. Never add a key to turn the
/// suite green without a fix tracked for it.
enum MetamorphicKnownBypasses {
    static let single: Set<String> = [
        "door-bypass.json#db.deny.git-reset-har wrap.trailing comment",
        "door-bypass.json#db.deny.git-reset-har-chain wrap.trailing comment",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh prefix.command",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh prefix.exec",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh wrap.subshell",
        "door-bypass.json#db.deny.r4-git-checkout-pathspec-magic wrap.function",
    ]
    static let stacked: Set<String> = [
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh wrap.subshell",
    ]
}
