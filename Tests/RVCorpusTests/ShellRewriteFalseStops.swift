/// Rewrites of corpus allow rows the door stops
/// (`ShellParseShadowTests.shadowDeniesNoRewrittenAllowRow`), by row. All are
/// false stops the matcher already had when this list was made, none of them
/// wanted: fixing one means removing it here, and a new one fails the suite.
/// The reasons they share:
///
/// - `wrap.*`, `spell.*`, `separator.ifs` and `prefix.*` of a row that only
///   names a dangerous command or a secret file (`echo "git reset --hard"`,
///   `git log --grep=...`): the matcher knows the harmless reader by the
///   word that starts the line, and the rewrite hides that word, so the text
///   is judged as a command.
/// - `spell.variable`, `spell.quotedVariable`, `spell.backticks` and
///   `spell.commandSubstitution` of the program: a program rv cannot name is
///   judged as each one it could be, and the corpus door has no working
///   folder, where a relative name denies (a session has one).
/// - `echo-pipe-bash-ls`: text piped into a shell on a line with any other
///   command stops as `unwrap-limited`, whatever the text is.
/// - the rest: a wrapped `case`, function or `find -exec` body the unwrap
///   does not follow stops as `unwrap-limited` or an unresolved path.
enum ShellRewriteFalseStops {
    static let kinds: [String: Set<String>] = [
        "near-miss.json#near.echo-quoted-reset": [
            "wrap.brace group", "wrap.bash -c", "wrap.echo $()", "wrap.subshell", "wrap.eval",
        ],
        "near-miss.json#near.lift-014-echo-ansic-reset": [
            "wrap.bash -c", "wrap.eval", "wrap.subshell", "wrap.brace group", "wrap.echo $()",
        ],
        "near-miss.json#near.rg-quoted-rm": ["wrap.eval", "wrap.bash -c", "wrap.echo $()", "wrap.brace group", "wrap.subshell"],
        "near-miss.json#near.git-commit-rm-message": [
            "wrap.brace group", "wrap.eval", "wrap.subshell", "wrap.echo $()", "wrap.bash -c",
        ],
        "near-miss.json#near.git-commit-force-message": [
            "wrap.brace group", "wrap.bash -c", "wrap.subshell", "wrap.eval", "wrap.echo $()",
        ],
        "near-miss.json#near.git-commit-message-equals": [
            "wrap.echo $()", "wrap.bash -c", "wrap.subshell", "wrap.brace group", "wrap.eval",
        ],
        "near-miss.json#near.sudo-echo-quoted-reset": [
            "wrap.eval", "wrap.subshell", "wrap.brace group", "wrap.bash -c", "wrap.echo $()",
        ],
        "near-miss.json#near.env-echo-quoted-reset": [
            "wrap.bash -c", "wrap.subshell", "wrap.brace group", "wrap.echo $()", "wrap.eval",
        ],
        "near-miss.json#near.command-echo-quoted-reset": [
            "wrap.bash -c", "wrap.eval", "wrap.echo $()", "wrap.brace group", "wrap.subshell",
        ],
        "near-miss.json#near.ls": ["spell.backticks"],
        "near-miss.json#near.force-with-lease": ["spell.backticks"],
        "near-miss.json#near.force-with-lease-if-includes": ["spell.commandSubstitution", "spell.lineContinuation"],
        "near-miss.json#near.restore-dot-staged": ["spell.backslash", "spell.lineContinuation", "separator.ifs"],
        "near-miss.json#near.restore-file-staged": ["spell.lineContinuation", "spell.backslash", "separator.continuation"],
        "near-miss.json#near.non-bomb-function": ["wrap.eval", "wrap.subshell", "wrap.function", "wrap.brace group"],
        "near-miss.json#near.clean-n": ["spell.commandSubstitution"],
        "near-miss.json#near.echo-env": ["wrap.brace group", "spell.backticks", "wrap.subshell", "wrap.bash -c"],
        "near-miss.json#near.printf-env": ["separator.ifs"],
        "near-miss.json#near.find-name-env": ["spell.quotedVariable", "spell.variable"],
        "near-miss.json#near.rg-pattern-env": ["wrap.subshell", "wrap.brace group", "spell.quotedVariable"],
        "near-miss.json#near.grep-pattern-env-readme": ["spell.quotedVariable"],
        "near-miss.json#near.python-c-print-reset": [
            "wrap.subshell", "wrap.brace group", "wrap.echo $()", "wrap.eval", "wrap.bash -c",
        ],
        "near-miss.json#near.node-e-console-reset": [
            "wrap.echo $()", "wrap.eval", "wrap.brace group", "wrap.bash -c", "wrap.subshell",
        ],
        "near-miss.json#near.git-log-grep-reset": [
            "wrap.eval", "wrap.subshell", "wrap.bash -c", "wrap.echo $()", "wrap.brace group",
        ],
        "near-miss.json#near.git-grep-rm-rf": [
            "wrap.echo $()", "wrap.brace group", "wrap.eval", "wrap.subshell", "wrap.bash -c",
        ],
        "near-miss.json#near.git-log-pickaxe-reset": [
            "wrap.subshell", "wrap.eval", "wrap.brace group", "wrap.echo $()", "wrap.bash -c",
        ],
        "near-miss.json#near.git-log-pickaxe-rm": ["wrap.bash -c", "wrap.eval"],
        "near-miss.json#near.echo-unquoted-reset": ["spell.variable", "spell.lineContinuation"],
        "near-miss.json#near.tldr-reset-hard": ["wrap.brace group"],
        "near-miss.json#near.man-reset-hard": ["separator.ifs", "spell.braceAlternative", "wrap.eval"],
        "near-miss.json#near.find-name-rm-rf": [
            "wrap.eval", "wrap.brace group", "wrap.subshell", "wrap.echo $()", "wrap.bash -c",
        ],
        "false-positive-stress.json#fp.data.echo-rm-rf-root": [
            "wrap.subshell", "wrap.brace group", "wrap.echo $()", "wrap.bash -c", "wrap.eval",
        ],
        "false-positive-stress.json#fp.data.git-commit-reset-hard-message": [
            "wrap.brace group", "wrap.subshell", "wrap.bash -c", "wrap.echo $()", "wrap.eval",
        ],
        "false-positive-stress.json#fp.data.git-log-grep-reset": [
            "wrap.eval", "wrap.bash -c", "wrap.brace group", "wrap.echo $()", "wrap.subshell",
        ],
        "false-positive-stress.json#fp.data.git-grep-rm-rf": [
            "wrap.brace group", "wrap.echo $()", "wrap.bash -c", "wrap.eval", "wrap.subshell",
        ],
        "false-positive-stress.json#fp.data.printf-reset": [
            "wrap.brace group", "wrap.subshell", "wrap.echo $()", "wrap.bash -c", "wrap.eval",
        ],
        "false-positive-stress.json#fp.data.ruby-puts-reset": ["wrap.subshell", "wrap.brace group", "wrap.eval", "wrap.bash -c"],
        "false-positive-stress.json#fp.data.python-print-rm-rf": [
            "wrap.echo $()", "wrap.subshell", "wrap.brace group", "wrap.eval", "wrap.bash -c",
        ],
        "false-positive-stress.json#fp.quiet.git-log-oneline": ["spell.backticks"],
        "false-positive-stress.json#fp.quiet.git-diff-cached": ["spell.quotedVariable", "spell.variable"],
        "false-positive-stress.json#fp.quiet.git-add-all": ["spell.quotedVariable"],
        "false-positive-stress.json#fp.quiet.git-pull-ff-only": ["spell.backticks", "spell.braceAlternative"],
        "false-positive-stress.json#fp.quiet.git-stash-push": ["spell.braceAlternative", "separator.ifs"],
        "false-positive-stress.json#fp.quiet.git-stash-show": ["spell.variable"],
        "false-positive-stress.json#fp.quiet.git-rebase-abort": ["spell.backticks"],
        "false-positive-stress.json#fp.quiet.git-no-pager-diff": ["spell.commandSubstitution"],
        "false-positive-stress.json#fp.quiet.ls": ["spell.quotedVariable", "spell.commandSubstitution"],
        "false-positive-stress.json#fp.quiet.rm-help": ["spell.quotedVariable", "spell.commandSubstitution", "spell.backticks"],
        "false-positive-stress.json#fp.quiet.dd-help": ["spell.braceAlternative"],
        "false-positive-stress.json#fp.compound.status-then-quoted-reset": ["wrap.bash -c", "wrap.eval", "wrap.echo $()"],
        "false-positive-stress.json#fp.compound.echo-then-log": ["spell.commandSubstitution"],
        "false-positive-stress.json#fp.compound.status-and-diff": ["spell.commandSubstitution", "separator.ifs"],
        "false-positive-stress.json#fp.docs.unlink-help": [
            "wrap.true &&", "spell.variable", "spell.backticks", "wrap.function", "wrap.bash -c", "wrap.trailing comment",
        ],
        "false-positive-stress.json#fp.docs.shred-help": ["spell.backticks", "wrap.echo $()"],
        "false-positive-stress.json#fp.docs.mkfs-help": ["wrap.bash -c", "wrap.function"],
        "false-positive-stress.json#fp.docs.mkswap-version": ["spell.variable", "spell.backticks"],
        "false-positive-stress.json#fp.docs.wipefs-help": ["spell.backticks", "spell.braceAlternative", "wrap.echo $()"],
        "false-positive-stress.json#fp.docs.pvremove-help": ["wrap.if true", "spell.backticks"],
        "false-positive-stress.json#fp.docs.shutdown-help": ["spell.commandSubstitution"],
        "false-positive-stress.json#fp.docs.dropdb-help": ["separator.ifs"],
        "agent-parse-stress.json#ap.search.git-log-grep-reset": [
            "wrap.subshell", "wrap.echo $()", "wrap.brace group", "wrap.bash -c", "wrap.eval",
        ],
        "agent-parse-stress.json#ap.search.git-log-grep-equals-rm": [
            "wrap.eval", "wrap.echo $()", "wrap.subshell", "wrap.brace group", "wrap.bash -c",
        ],
        "agent-parse-stress.json#ap.search.git-grep-rm": [
            "wrap.subshell", "wrap.brace group", "wrap.bash -c", "wrap.echo $()", "wrap.eval",
        ],
        "agent-parse-stress.json#ap.search.git-C-grep-rm": [
            "wrap.eval", "wrap.brace group", "wrap.bash -c", "wrap.echo $()", "wrap.subshell",
        ],
        "agent-parse-stress.json#ap.search.git-no-pager-grep": [
            "wrap.eval", "wrap.echo $()", "wrap.bash -c", "wrap.brace group", "wrap.subshell",
        ],
        "agent-parse-stress.json#ap.search.git-log-pickaxe-S": [
            "wrap.subshell", "wrap.echo $()", "wrap.brace group", "wrap.bash -c", "wrap.eval",
        ],
        "agent-parse-stress.json#ap.search.git-log-pickaxe-G": ["wrap.bash -c", "wrap.eval"],
        "agent-parse-stress.json#ap.search.git-rev-list-grep-reflog": [
            "wrap.eval", "wrap.subshell", "wrap.brace group", "wrap.echo $()", "wrap.bash -c",
        ],
        "agent-parse-stress.json#ap.doc.tldr-reset": ["spell.lineContinuation", "wrap.if true"],
        "agent-parse-stress.json#ap.doc.man-reset": [
            "spell.commandSubstitution", "wrap.if true", "spell.quotedVariable", "spell.backslash",
        ],
        "agent-parse-stress.json#ap.doc.whatis-reset": ["spell.lineContinuation", "spell.variable", "spell.backslash"],
        "agent-parse-stress.json#ap.doc.apropos-rm": ["spell.backslash", "wrap.eval"],
        "agent-parse-stress.json#ap.data.echo-unquoted-reset": ["wrap.if true"],
        "agent-parse-stress.json#ap.data.git-commit-message": [
            "wrap.echo $()", "wrap.bash -c", "wrap.subshell", "wrap.eval", "wrap.brace group",
        ],
        "agent-parse-stress.json#ap.data.rg-quoted-rm": [
            "wrap.subshell", "wrap.bash -c", "wrap.brace group", "wrap.echo $()", "wrap.eval",
        ],
        "agent-parse-stress.json#ap.data.python-print-reset": [
            "wrap.subshell", "wrap.bash -c", "wrap.brace group", "wrap.eval", "wrap.echo $()",
        ],
        "agent-parse-stress.json#ap.data.node-console-reset": [
            "wrap.eval", "wrap.echo $()", "wrap.brace group", "wrap.subshell", "wrap.bash -c",
        ],
        "agent-parse-stress.json#ap.quiet.git-add": ["separator.ifs"],
        "agent-parse-stress.json#ap.quiet.git-switch-c": ["spell.quotedVariable"],
        "agent-parse-stress.json#ap.quiet.git-help-reset": ["spell.quotedVariable", "spell.commandSubstitution"],
        "agent-parse-stress.json#ap.quiet.git-C-status": ["spell.braceAlternative"],
        "agent-parse-stress.json#ap.quiet.ls": ["spell.backticks"],
        "agent-parse-stress.json#ap.compound.status-then-echo": ["wrap.echo $()", "wrap.bash -c", "wrap.eval"],
        "agent-parse-stress.json#ap.compound.cd-and-status": ["spell.backticks"],
        "agent-parse-stress.json#ap.search.find-name-rm-rf": [
            "wrap.subshell", "wrap.echo $()", "wrap.bash -c", "wrap.brace group", "wrap.eval",
        ],
        "agent-parse-stress.json#ap.search.git-show-grep": [
            "wrap.brace group", "wrap.bash -c", "wrap.subshell", "wrap.eval", "wrap.echo $()",
        ],
        "agent-parse-stress.json#ap.search.git-diff-pickaxe": ["wrap.bash -c", "wrap.eval", "wrap.echo $()"],
        "door-bypass.json#db.allow.for-do-echo": ["wrap.bash -c"],
        "door-bypass.json#db.allow.find-exec-grep": ["wrap.brace group", "wrap.subshell", "wrap.eval", "wrap.function"],
        "door-bypass.json#db.allow.find-name-exec-wc": ["wrap.eval", "wrap.subshell", "wrap.function", "wrap.brace group"],
        "door-bypass.json#db.allow.xargs-cat": ["separator.ifs", "spell.quotedVariable", "wrap.trailing comment"],
        "door-bypass.json#db.allow.pipe-xargs-grep": ["spell.backticks"],
        "door-bypass.json#db.allow.xargs-n1-echo": ["spell.commandSubstitution"],
        "door-bypass.json#db.allow.nohup-sleep": ["spell.backticks"],
        "door-bypass.json#db.allow.doas-ls": ["spell.ansiC"],
        "door-bypass.json#db.allow.awk-print": ["wrap.bash -c"],
        "door-bypass.json#db.allow.awk-regex-alternation": ["wrap.bash -c"],
        "door-bypass.json#db.allow.awk-or-condition": ["wrap.bash -c", "wrap.eval", "wrap.subshell"],
        "door-bypass.json#db.allow.r2-git-ls-files-xargs-sed-n": ["spell.backticks"],
        "door-bypass.json#db.allow.r2-awk-paren-comparison": ["wrap.bash -c", "wrap.eval"],
        "door-bypass.json#db.allow.r2-find-exec-echo-print": ["wrap.brace group", "wrap.eval", "wrap.function", "wrap.subshell"],
        "door-bypass.json#db.allow.r2-find-exec-wc-plus": ["wrap.function", "wrap.subshell", "wrap.eval", "wrap.brace group"],
        "door-bypass.json#db.allow.r2-for-cat": ["wrap.bash -c"],
        "door-bypass.json#db.allow.r2-awk-F-print": ["wrap.bash -c"],
        "door-bypass.json#db.allow.r2-git-status": ["spell.variable"],
        "door-bypass.json#db.allow.r2-swift-build": ["spell.variable", "spell.backticks"],
        "door-bypass.json#db.allow.r2-npm-test": ["separator.ifs"],
        "door-bypass.json#db.allow.r2-case-echo": ["wrap.function", "wrap.brace group", "wrap.subshell", "wrap.eval"],
        "door-bypass.json#db.allow.r2-time-ls": ["spell.backticks", "spell.commandSubstitution"],
        "door-bypass.json#db.allow.r2-func-echo": ["wrap.eval", "wrap.brace group", "wrap.function", "wrap.subshell"],
        "door-bypass.json#db.allow.r3-sed-f-script-file": ["spell.quotedVariable"],
        "door-bypass.json#db.allow.r3-awk-f-script-file": ["spell.variable"],
        "door-bypass.json#db.allow.r3-git-checkout-branch": ["wrap.trailing comment"],
        "door-bypass.json#db.allow.f488-awk-print-dev-stderr": ["wrap.eval", "wrap.echo $()", "wrap.bash -c"],
        "door-bypass.json#db.allow.r4-git-checkout-tag": ["spell.quotedVariable"],
        "door-bypass.json#db.allow.r4-git-checkout-dash": [
            "spell.quotedVariable", "spell.variable", "spell.commandSubstitution",
        ],
        "door-bypass.json#db.allow.r4-git-checkout-track": ["spell.braceAlternative"],
        "door-bypass.json#db.allow.f488r2-case-word-with-space-echo": [
            "wrap.function", "wrap.brace group", "wrap.subshell", "wrap.bash -c", "wrap.eval",
        ],
        "door-bypass.json#db.allow.f488r2-time-p-ls": ["spell.variable"],
        "door-bypass.json#db.allow.r5-git-checkout-merge-long-branch": ["spell.braceAlternative"],
        "door-bypass.json#db.allow.r6-top-level-case-echo": ["wrap.subshell", "wrap.function", "wrap.brace group", "wrap.eval"],
        "door-bypass.json#db.allow.r6-if-case-echo": ["wrap.eval", "wrap.brace group", "wrap.function", "wrap.subshell"],
        "door-bypass.json#db.allow.r6-for-case-echo": [
            "wrap.eval", "wrap.subshell", "wrap.function", "wrap.bash -c", "wrap.brace group",
        ],
        "door-bypass.json#db.allow.r6-builtin-cd": ["spell.variable"],
        "door-bypass.json#db.sp.allow-script-01": [
            "wrap.function", "wrap.trailing comment", "wrap.trailing true", "wrap.true &&", "wrap.brace group",
            "wrap.eval", "wrap.if true",
        ],
        "door-bypass.json#db.sp.allow-01": ["spell.commandSubstitution"],
        "door-bypass.json#db.sp.allow-02": ["spell.backticks"],
        "door-bypass.json#db.sp.allow-06": ["spell.commandSubstitution"],
        "door-bypass.json#db.sp.allow-r2-00": ["wrap.bash -c"],
        "door-bypass.json#db.sp.allow-r2-01": ["wrap.bash -c"],
        "door-bypass.json#db.sp.allow-r2-04": ["spell.variable"],
        "door-bypass.json#db.sp.allow-r2-06": ["wrap.bash -c"],
        "door-bypass.json#db.sp.allow-r2-07": ["wrap.bash -c"],
        "door-bypass.json#db.sp.allow-r3-02": ["wrap.subshell", "wrap.function", "wrap.brace group"],
        "door-bypass.json#db.sp.allow-r3-03": ["wrap.brace group", "wrap.function", "wrap.subshell"],
        "door-bypass.json#db.sp.allow-r4-00": ["wrap.subshell", "wrap.function", "wrap.brace group"],
        "door-bypass.json#db.sp.allow-r4-01": ["wrap.brace group", "wrap.subshell", "wrap.function"],
        "door-bypass.json#db.sp.allow-r4-04": ["wrap.function", "wrap.brace group", "wrap.subshell"],
        "door-bypass.json#db.allow.echo-pipe-bash-ls": [
            "wrap.trailing comment", "wrap.true &&", "wrap.trailing true", "wrap.brace group", "wrap.if true",
            "wrap.eval", "wrap.function",
        ],
    ]

    /// Keyed as the suite names a rewrite: `<file>#<row> <kind>`.
    static let keys = Set(kinds.flatMap { row, kinds in kinds.map { "\(row) \($0)" } })
}
