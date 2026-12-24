/// Bypasses ShellMetamorphicTests found that are not fixed yet, as
/// "<seed row> <rewrite classes>" keys (each finding is shrunk to the fewest
/// rewrites that still allow). A key here is a real hole in the shell
/// matcher, tracked for a fix, not an accepted behaviour: the suite fails on
/// any new key, and on the default seed it fails on a listed key that stops
/// reproducing, so remove keys as fixes land. Never add a key to turn the
/// suite green without a fix tracked for it.
enum MetamorphicKnownBypasses {
    static let single: Set<String> = [
        "deny.json#deny.branch-force-delete spell.commandSubstitution",
        "deny.json#deny.chained-git-reset spell.backticks",
        "deny.json#deny.checkout-ref-discard spell.backticks",
        "deny.json#deny.clean-force spell.backticks",
        "deny.json#deny.find-delete-src spell.backticks",
        "deny.json#deny.or-reset spell.commandSubstitution",
        "deny.json#deny.pipe-reset spell.commandSubstitution",
        "deny.json#deny.quoted-subcommand-push wrap.bash -c",
        "deny.json#deny.secret-cat-env spell.backticks",
        "deny.json#deny.secret-grep-f-env spell.backticks",
        "deny.json#deny.secret-grep-f-env spell.commandSubstitution",
        "deny.json#deny.stash-clear spell.backticks",
        "deny.json#deny.sudo-reset spell.backticks",
        "door-bypass.json#db.deny.f488-xargs-busybox-rm prefix.assignment",
        "door-bypass.json#db.deny.f488-xargs-doas-u-rm prefix.assignment",
        "door-bypass.json#db.deny.git-clean-forc spell.commandSubstitution",
        "door-bypass.json#db.deny.git-reset-har wrap.trailing comment",
        "door-bypass.json#db.deny.git-reset-har-chain wrap.trailing comment",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh prefix.command",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh prefix.exec",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh prefix.nohup",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh wrap.subshell",
        "door-bypass.json#db.deny.r2-awk-f-dash prefix.assignment",
        "door-bypass.json#db.deny.r2-awk-f-dash spell.commandSubstitution",
        "door-bypass.json#db.deny.r2-awk-f-dev-stdin prefix.assignment",
        // Listed as a single-rewrite key until S1; the stacked shrink lands
        // here now that its other subsets deny. `${IFS}`: S4.
        "door-bypass.json#db.deny.r2-git-checkout-f-two-pathspecs spell.backticks",
        "door-bypass.json#db.deny.r2-git-checkout-f-two-pathspecs spell.commandSubstitution",
        "door-bypass.json#db.deny.r2-git-checkout-force-two-pathspecs spell.backticks",
        "door-bypass.json#db.deny.r2-xargs-arg-file prefix.assignment",
        "door-bypass.json#db.deny.r2-xargs-delimiter prefix.assignment",
        "door-bypass.json#db.deny.r2-xargs-eof-eq prefix.assignment",
        "door-bypass.json#db.deny.r2-xargs-unknown-long prefix.assignment",
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.brace group",
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.function",
        // Listed as a single-rewrite key until S1; the stacked shrink lands
        // here now that its other subsets deny. Compound bodies: S2.
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.if true",
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.subshell",
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.true &&",
        "door-bypass.json#db.deny.r3-abs-xargs-rm prefix.assignment",
        "door-bypass.json#db.deny.r4-git-checkout-conflict-file spell.backticks",
        "door-bypass.json#db.deny.r4-git-checkout-conflict-file spell.commandSubstitution",
        "door-bypass.json#db.deny.r4-git-checkout-ours-file spell.backticks",
        "door-bypass.json#db.deny.r4-git-checkout-ours-file spell.commandSubstitution",
        "door-bypass.json#db.deny.r4-git-checkout-pathspec-from-file spell.backticks",
        "door-bypass.json#db.deny.r4-git-checkout-pathspec-magic wrap.function",
        "door-bypass.json#db.deny.r4-git-checkout-theirs-file spell.commandSubstitution",
        "door-bypass.json#db.deny.r4-sed-f-dev-stdin prefix.assignment",
    ]
    static let stacked: Set<String> = [
        // New seed rows move the random draw: these came up with the folder and
        // client rows of 2026-12-24, and main at 2ec3ce3 allows each too.
        "deny.json#deny.branch-force-delete spell.commandSubstitution",
        "deny.json#deny.find-delete-src spell.emptyDoubleQuotes+wrap.bash -c",
        "deny.json#deny.secret-cat-env spell.quotedTail+wrap.bash -c",
        "door-bypass.json#db.deny.f488-xargs-doas-u-rm prefix.assignment",
        "door-bypass.json#db.deny.obfuscated-rvd-stop-pipe-sh prefix.envAssignment",
        "door-bypass.json#db.deny.r2-awk-f-dash spell.commandSubstitution",
        "door-bypass.json#db.deny.r2-git-checkout-f-two-pathspecs spell.commandSubstitution",
        "door-bypass.json#db.deny.r2-xargs-delimiter prefix.assignment",
        "door-bypass.json#db.deny.r3-git-checkout-dot spell.commandSubstitution",
        "door-bypass.json#db.deny.r4-git-checkout-pathspec-magic wrap.function",
        "door-bypass.json#db.deny.r4-git-checkout-pathspec-magic wrap.subshell+wrap.if true",
        // Drawn before.
        // Listed as a single-rewrite key until S1; the stacked shrink lands
        // here now that its other subsets deny. `${IFS}`: S4.
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.function",
        // Listed as a single-rewrite key until S1; the stacked shrink lands
        // here now that its other subsets deny. Compound bodies: S2.
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.if true",
        "door-bypass.json#db.deny.r3-abs-time-rm wrap.true &&",
    ]
}
