#!/bin/sh
# Real-run tests for rv-box-turns (needs git and flock, no root):
#   Packages/rv-microvm/image/guest-init/turns-test.sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
turns="$here/rv-box-turns"
failures=0
check() {
    name=$1; shift
    if "$@"; then echo "ok   $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
}
for tool in git flock; do
    command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool is missing"; exit 0; }
done
export RV_TURNS_DIR="$work/project/.rv-turns" RV_TURNS_TREE="$work/project/tree"
export RV_TURNS_WORKTREES="$work/project/worktrees" RV_TURNS_SEATS="$work/project/.rv-turns-seats"
tree=$RV_TURNS_TREE
mkdir -p "$tree/src" "$tree/node_modules/pkg" "$tree/.git"
echo one > "$tree/src/a.txt"
echo keep > "$tree/README"
echo dep > "$tree/node_modules/pkg/index.js"
echo '[core]' > "$tree/.git/config"
echo 'secret.log' > "$tree/.gitignore"
printf 'a\r\nb\r\n' > "$tree/crlf.txt"
echo '* text=auto eol=lf' > "$tree/.gitattributes"

# Hooks run in the agent's working directory: the seat's tree.
cd "$tree"
check "nothing to undo before any checkpoint" sh -c "'$turns' undo >/dev/null; [ \$? -eq 3 ]"
"$turns" checkpoint start
check "the start checkpoint lists nothing to undo" sh -c "[ -z \"\$('$turns' list)\" ]"
check "nothing to undo with only the start" sh -c "'$turns' undo >/dev/null; [ \$? -eq 3 ]"

# Turn 1: edit, add, delete.
echo two > "$tree/src/a.txt"
echo new > "$tree/src/b.txt"
rm "$tree/README"
"$turns" checkpoint turn '{"type":"agent-turn-complete"}'
# Turn 2: one more file; a build folder and an ignored file change too.
echo three > "$tree/src/c.txt"
echo dep2 > "$tree/node_modules/pkg/index.js"
echo log > "$tree/secret.log"
"$turns" checkpoint turn
"$turns" checkpoint turn   # nothing changed: no new checkpoint

list=$("$turns" list)
check "two turns listed, newest first" sh -c "[ \$(printf '%s\n' \"\$1\" | wc -l) -eq 2 ] && printf '%s\n' \"\$1\" | head -1 | grep -q '^turn	1	[0-9]*	turn	1	src/c.txt\$'" _ "$list"
check "the older turn names its three files" sh -c "printf '%s\n' \"\$1\" | sed -n 2p | grep -q '	turn	3	README, src/a.txt, src/b.txt\$'" _ "$list"

out=$("$turns" undo)
check "undo reports the turn it rewound" sh -c "printf '%s\n' \"\$1\" | grep -q '^undone	[0-9]*	turn	1	src/c.txt\$'" _ "$out"
check "undo removes what the last turn added" test ! -e "$tree/src/c.txt"
check "undo leaves the build folder alone" grep -q dep2 "$tree/node_modules/pkg/index.js"
check "undo leaves ignored names alone" test -f "$tree/secret.log"
check "undo leaves the project's .git alone" grep -q core "$tree/.git/config"
check "one turn left" sh -c "[ \$('$turns' list | wc -l) -eq 1 ]"

# A change after the last checkpoint is set aside, not lost.
echo scratch > "$tree/src/scratch.txt"
out=$("$turns" undo)
check "newer changes are set aside first" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -q '^aside	1\$'" _ "$out"
check "undo again goes one more turn back" sh -c "grep -q one '$tree/src/a.txt' && [ ! -e '$tree/src/b.txt' ] && grep -q keep '$tree/README' && [ ! -e '$tree/src/scratch.txt' ]"
check "the set-aside state is kept" sh -c "git --git-dir='$RV_TURNS_DIR' for-each-ref refs/rv/aside | grep -q commit"
check "line endings come back byte for byte" sh -c "printf 'a\r\nb\r\n' | cmp -s - '$tree/crlf.txt'"
check "the start is the floor" sh -c "'$turns' undo >/dev/null; [ \$? -eq 3 ]"

# Links are restored as links, never written through.
mkdir -p "$work/outside"
echo safe > "$work/outside/f"
ln -s "$work/outside" "$tree/link"
"$turns" checkpoint turn
rm "$tree/link"; mkdir "$tree/link"; echo x > "$tree/link/f"
"$turns" checkpoint turn
"$turns" undo >/dev/null
check "a link comes back as a link, the outside untouched" sh -c "[ -L '$tree/link' ] && grep -q safe '$work/outside/f'"

check "a tampered exclude list is rewritten" sh -c "echo '*' > '$RV_TURNS_DIR/info/exclude'; '$turns' checkpoint turn; grep -q node_modules '$RV_TURNS_DIR/info/exclude' && ! grep -qx '\*' '$RV_TURNS_DIR/info/exclude'"
check "checkpoint never fails a hook" sh -c "RV_TURNS_TREE='$work/none' '$turns' checkpoint turn 2>/dev/null"
check "checkpoint refuses an unknown kind quietly" sh -c "'$turns' checkpoint bogus 2>/dev/null"
check "undo with no tree fails closed" sh -c "RV_TURNS_TREE='$work/none' '$turns' undo 2>/dev/null; [ \$? -eq 1 ]"
check "an unknown verb fails" sh -c "! '$turns' bogus 2>/dev/null"

# One record per seat. A checkpoint from outside every tree records
# nothing; one from a subfolder records the seat it is in.
before=$("$turns" list | wc -l)
echo outside-change > "$tree/src/d.txt"
(cd "$work" && "$turns" checkpoint turn)
check "a checkpoint outside every seat's tree records nothing" sh -c "[ \$('$turns' list | wc -l) -eq $before ]"
(cd "$tree/src" && "$turns" checkpoint turn)
check "a checkpoint from a subfolder records its seat" sh -c "[ \$('$turns' list | wc -l) -eq $((before + 1)) ]"
seat="$RV_TURNS_WORKTREES/codex-1"
mkdir -p "$seat"
echo 'gitdir: /elsewhere' > "$seat/.git"
echo s1 > "$seat/s.txt"
(cd "$seat" && "$turns" checkpoint start)
echo s2 > "$seat/s.txt"
(cd "$seat" && "$turns" checkpoint turn)
check "a joining seat's turns go to its own record" sh -c \
    "[ \$('$turns' --seat codex-1 list | wc -l) -eq 1 ] && [ \$('$turns' list | wc -l) -eq $((before + 1)) ] && [ -d '$RV_TURNS_SEATS/codex-1/objects' ]"
"$turns" --seat codex-1 undo >/dev/null
check "undo of a seat rewinds that seat only" sh -c "grep -q s1 '$seat/s.txt' && grep -q outside-change '$tree/src/d.txt' && grep -q gitdir '$seat/.git'"
check "the main seat's record is untouched by a seat's undo" sh -c "[ \$('$turns' list | wc -l) -eq $((before + 1)) ]"
check "a seat name that is not rv's is refused" sh -c "! '$turns' --seat ../x list 2>/dev/null && ! '$turns' --seat codex-0 undo 2>/dev/null"
check "a folder in the worktrees that is no seat records nothing" sh -c \
    "mkdir -p '$RV_TURNS_WORKTREES/odd' && cd '$RV_TURNS_WORKTREES/odd' && '$turns' checkpoint turn && [ ! -e '$RV_TURNS_SEATS/odd' ]"

# Busy and idle, and what changed since the newest checkpoint.
check "now with no record yet is unknown and empty" sh -c \
    "[ \"\$(RV_TURNS_DIR='$work/fresh/.rv-turns' '$turns' now)\" = \"\$(printf 'now\tunknown\t\t0\t')\" ]"
"$turns" checkpoint turn
check "a checkpoint leaves the seat idle with nothing changed" sh -c \
    "'$turns' now | grep -q '^now	idle	[0-9][0-9]*	0	\$'"
"$turns" mark busy
check "mark busy makes the seat busy" sh -c "'$turns' now | grep -q '^now	busy	[0-9][0-9]*	0	\$'"
check "mark busy records no checkpoint" sh -c "[ \$('$turns' list | wc -l) -eq $((before + 1)) ]"
echo now-a > "$tree/src/n1.txt"
echo now-b > "$tree/src/n2.txt"
echo now-c > "$tree/src/n3.txt"
echo changed > "$tree/src/a.txt"
echo ignored > "$tree/secret.log"
echo dep3 > "$tree/node_modules/pkg/index.js"
check "now counts new and changed files, names three, skips ignored ones" sh -c \
    "'$turns' now | grep -q '^now	busy	[0-9][0-9]*	4	src/a.txt, src/n1.txt, src/n2.txt\$'"
check "now records nothing" sh -c "[ \$('$turns' list | wc -l) -eq $((before + 1)) ]"
check "the seat's own state is apart" sh -c "'$turns' --seat codex-1 now | grep -q '^now	idle	[0-9][0-9]*	0	\$'"
(cd "$work" && "$turns" mark busy)
check "mark busy outside every seat's tree marks nothing" sh -c "'$turns' --seat codex-1 now | grep -q '^now	idle	'"
"$turns" checkpoint turn
check "the next checkpoint makes the seat idle again" sh -c "'$turns' now | grep -q '^now	idle	[0-9][0-9]*	0	\$'"
rm -f "$RV_TURNS_DIR.state"; ln -s /etc/hostname "$RV_TURNS_DIR.state"
check "a linked mark reads as unknown" sh -c "'$turns' now | grep -q '^now	unknown		0	\$'"
"$turns" mark busy
check "mark replaces a link rather than write through it" sh -c "[ ! -L '$RV_TURNS_DIR.state' ] && '$turns' now | grep -q '^now	busy	'"
check "mark takes busy only, and never fails a hook" sh -c "'$turns' mark idle 2>/dev/null && '$turns' now | grep -q '^now	busy	'"
check "log lists every mark, oldest first, busy and idle" sh -c \
    "'$turns' log | grep -q '^mark	busy	[0-9][0-9]*\$' && '$turns' log | grep -q '^mark	idle	[0-9][0-9]*\$' && ! '$turns' log | grep -qv '^mark	'"
log_before=$("$turns" log | wc -l)
"$turns" checkpoint turn
check "a turn that changed nothing still logs its end" sh -c "[ \$('$turns' log | wc -l) -eq $((log_before + 1)) ] && '$turns' log | tail -1 | grep -q '^mark	idle	'"
check "the seat's log is apart" sh -c "! '$turns' --seat codex-1 log | grep -q busy"
rm -f "$RV_TURNS_DIR.log"; ln -s /etc/hostname "$RV_TURNS_DIR.log"
check "a linked log reads as empty and is not written through" sh -c "'$turns' mark busy; [ -z \"\$('$turns' log)\" ] && ! grep -q busy /etc/hostname"
rm -f "$RV_TURNS_DIR.log"

# ── The control center's verbs: diff, stat, preview, restore, rewind, redo.
export RV_TURNS_DIR="$work/cc/.rv-turns" RV_TURNS_TREE="$work/cc/tree"
cc=$RV_TURNS_TREE
shadow_git() { GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t git --git-dir="$RV_TURNS_DIR" --work-tree="$cc" "$@"; }
snap() { rm -rf "$work/snap-$1"; mkdir -p "$work/snap-$1"; (cd "$cc" && tar -cf - --exclude=./node_modules .) | (cd "$work/snap-$1" && tar -xf -); }
same_as() { diff -r -x node_modules -x secret.log "$work/snap-$1" "$cc" >/dev/null 2>&1; }
status_of() { "$turns" "$@" >/dev/null 2>&1; echo $?; }
mkdir -p "$cc/src" "$cc/node_modules" "$work/outside2"
echo safe > "$work/outside2/f"
cd "$cc"
check "diff before any record is nothing" sh -c "[ \$('$turns' diff now >/dev/null 2>&1; echo \$?) -eq 3 ] && [ ! -e '$RV_TURNS_DIR' ]"
check "redo before any record is nothing" sh -c "[ \$('$turns' redo >/dev/null 2>&1; echo \$?) -eq 3 ]"
printf 'a\nb\nc\n' > src/a.txt
echo keep > README
printf 'x\0y' > bin.dat
echo 'secret.log' > .gitignore
# The project asks for a diff driver, binary and a filter; none applies.
printf '* binary\n*.txt diff=evil filter=evil\n' > .gitattributes
"$turns" checkpoint start
snap start
# The record's own config asks for an external diff, a textconv, a clean
# filter, colour and no prefixes: the verbs keep their own format.
shadow_git config diff.external "sh -c 'touch $work/pwned'"
shadow_git config diff.evil.textconv "sh -c 'touch $work/pwned; cat'"
shadow_git config filter.evil.clean "sh -c 'touch $work/pwned; cat'"
shadow_git config color.ui always
shadow_git config diff.noprefix true
shadow_git config diff.algorithm patience
# Turn A (3 once two more come): a changed line, a new file.
printf 'a\nB\nc\n' > src/a.txt
echo new > src/new.txt
"$turns" checkpoint turn
snap a
# Turn B: a file goes, a binary changes, an odd name comes.
rm README
printf 'x\0z' > bin.dat
echo odd > "$cc/odd
name"
"$turns" checkpoint turn
snap b
# Turn C (1, the newest): one line more.
printf 'a\nB\nc\nd\n' > src/a.txt
"$turns" checkpoint turn
snap c
echo scratch > src/scratch.txt
echo ignored > secret.log

out=$("$turns" diff turn 1)
check "diff turn 1 is turn C's change, complete" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -qx 'diff	complete' && printf '%s\n' \"\$1\" | grep -qx 'diff --git a/src/a.txt b/src/a.txt' && printf '%s\n' \"\$1\" | grep -qx '+d' && ! printf '%s\n' \"\$1\" | grep -q new.txt" _ "$out"
check "the record's config and the project's attributes change nothing" sh -c "[ ! -e '$work/pwned' ] && ! printf '%s' \"\$1\" | grep -q \"\$(printf '\033')\" && ! printf '%s\n' \"\$1\" | grep -q '^Binary'" _ "$out"
out=$("$turns" diff turn 3)
check "diff turn 3 is turn A's change" sh -c "printf '%s\n' \"\$1\" | grep -qx -- '-b' && printf '%s\n' \"\$1\" | grep -qx '+B' && printf '%s\n' \"\$1\" | grep -qx '+++ b/src/new.txt'" _ "$out"
out=$("$turns" diff turn 3 src/new.txt)
check "diff turn 3 of one path shows that path only" sh -c "printf '%s\n' \"\$1\" | grep -q new.txt && ! printf '%s\n' \"\$1\" | grep -q a.txt" _ "$out"
out=$("$turns" diff turn 2)
check "a binary file is named, not shown" sh -c "printf '%s\n' \"\$1\" | grep -qx 'Binary files a/bin.dat and b/bin.dat differ' && printf '%s\n' \"\$1\" | grep -q 'odd.nname'" _ "$out"
out=$("$turns" diff now)
check "diff now shows new files since the newest checkpoint, not ignored ones" sh -c "printf '%s\n' \"\$1\" | grep -qx '+scratch' && ! printf '%s\n' \"\$1\" | grep -q secret" _ "$out"
out=$("$turns" diff all)
check "diff all is the tree against where the record starts" sh -c "printf '%s\n' \"\$1\" | grep -qx '+++ b/src/scratch.txt' && printf '%s\n' \"\$1\" | grep -qx -- '--- a/README' && printf '%s\n' \"\$1\" | grep -qx '+d'" _ "$out"
check "diff all of one path" sh -c "'$turns' diff all README | grep -qx -- '-keep' && ! '$turns' diff all README | grep -q a.txt"
check "a glob is a name, not a pattern" sh -c "[ \"\$('$turns' diff all '*')\" = \"\$(printf 'diff\tcomplete')\" ]"
check "the reads record no checkpoint and leave the tree" sh -c "[ \$('$turns' list | wc -l) -eq 3 ] && [ -f src/scratch.txt ] && grep -qx d src/a.txt"
out=$(RV_TURNS_OUTPUT_MAX=100 "$turns" diff all)
check "a long diff is cut at the budget and says so" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -qx 'diff	cut' && [ \$(printf '%s' \"\$1\" | wc -c) -le 110 ]" _ "$out"
check "a turn past the record fails" sh -c "[ \$('$turns' diff turn 4 >/dev/null 2>&1; echo \$?) -eq 1 ]"
for word in 0 01 -1 1x '' 10000 ' 1' '1
'; do
    check "turn number '$word' is refused" sh -c "[ \$('$turns' diff turn \"\$1\" >/dev/null 2>&1; echo \$?) -eq 1 ] && [ \$('$turns' preview \"\$1\" >/dev/null 2>&1; echo \$?) -eq 1 ] && [ \$('$turns' rewind \"\$1\" >/dev/null 2>&1; echo \$?) -eq 1 ]" _ "$word"
done
check "diff takes a span" sh -c "! '$turns' diff 2>/dev/null && ! '$turns' diff yesterday 2>/dev/null && ! '$turns' diff now a b 2>/dev/null && ! '$turns' stat now README 2>/dev/null"
echo inside > "$work/cc/x"
for bad in ../x src/../../x /etc/passwd -rf --output=/tmp/o . .. ./src src/ src//a.txt .git .GIT/config src/.git/x 'a
b' "$(printf 'a\tb')" "$(printf 'a\033b')"; do
    check "path '$bad' is refused before anything runs" sh -c "[ \$('$turns' diff now \"\$1\" >/dev/null 2>&1; echo \$?) -eq 1 ] && [ \$('$turns' restore 1 \"\$1\" >/dev/null 2>&1; echo \$?) -eq 1 ]" _ "$bad"
done
check "a refused path changed nothing" sh -c "grep -qx inside '$work/cc/x' && [ ! -e /tmp/o ] && [ \$('$turns' list | wc -l) -eq 3 ] && ! git --git-dir='$RV_TURNS_DIR' for-each-ref refs/rv | grep -q ."
check "a path past 1024 bytes is refused" sh -c "[ \$('$turns' diff now \"\$(printf '%01025d' 0)\" >/dev/null 2>&1; echo \$?) -eq 1 ]"

out=$("$turns" stat turn 3)
check "stat counts lines per file" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -qx 'stat	2	2' && printf '%s\n' \"\$1\" | grep -qx 'file	1	1	src/a.txt' && printf '%s\n' \"\$1\" | grep -qx 'file	1	0	src/new.txt'" _ "$out"
out=$("$turns" stat turn 2)
check "stat marks binaries and quotes odd names on one line" sh -c "printf '%s\n' \"\$1\" | grep -qx 'file	-	-	bin.dat' && printf '%s\n' \"\$1\" | grep -qx 'file	0	1	README' && printf '%s\n' \"\$1\" | grep -qx 'file	1	0	\"odd\\\\nname\"' && [ \$(printf '%s\n' \"\$1\" | wc -l) -eq 4 ]" _ "$out"
check "stat now and stat all" sh -c "'$turns' stat now | grep -qx 'file	1	0	src/scratch.txt' && '$turns' stat all | head -1 | grep -q '^stat	6	6\$'"
check "a long stat lists fewer than it counts" sh -c "RV_TURNS_OUTPUT_MAX=40 '$turns' stat all | head -1 | grep -q '^stat	6	[0-2]\$'"

out=$("$turns" preview 3)
check "preview names the turns taken back" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -qx 'preview	3	2	1' && printf '%s\n' \"\$1\" | grep -qx 'turns	2	2' && printf '%s\n' \"\$1\" | grep -q '^turn	1	[0-9]*	turn	1	src/a.txt\$' && printf '%s\n' \"\$1\" | grep -q '^turn	2	[0-9]*	turn	3	'" _ "$out"
check "preview counts the files it would take back" sh -c "printf '%s\n' \"\$1\" | grep -qx 'stat	5	5' && printf '%s\n' \"\$1\" | grep -qx 'file	1	0	src/scratch.txt' && printf '%s\n' \"\$1\" | grep -qx 'file	1	0	\"odd\\\\nname\"' && printf '%s\n' \"\$1\" | grep -qx 'file	0	1	README'" _ "$out"
check "preview 1 takes back only what changed since" sh -c "'$turns' preview 1 | head -1 | grep -qx 'preview	1	0	1' && '$turns' preview 1 | grep -qx 'turns	0	0'"
check "preview changes nothing" sh -c "[ \$('$turns' list | wc -l) -eq 3 ] && [ -f src/scratch.txt ] && ! git --git-dir='$RV_TURNS_DIR' for-each-ref refs/rv | grep -q ."
check "preview past the record fails" sh -c "[ \$('$turns' preview 4 >/dev/null 2>&1; echo \$?) -eq 1 ] && ! '$turns' preview 2>/dev/null && ! '$turns' preview 1 2 2>/dev/null"

out=$("$turns" restore 1 src/a.txt)
check "restore puts a file back as it was before the turn, setting the rest aside" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -qx 'aside	1' && printf '%s\n' \"\$1\" | sed -n 2p | grep -qx 'restored	1	written' && cmp -s src/a.txt '$work/snap-b/src/a.txt' && [ -f src/scratch.txt ]" _ "$out"
check "the set-aside state keeps the file as it was" sh -c "git --git-dir='$RV_TURNS_DIR' show \"\$(git --git-dir='$RV_TURNS_DIR' for-each-ref --format='%(objectname)' refs/rv/aside | head -1):src/a.txt\" | grep -qx d"
check "restore again has nothing to do" sh -c "[ \$('$turns' restore 1 src/a.txt >/dev/null 2>&1; echo \$?) -eq 3 ]"
out=$("$turns" restore 3 src/new.txt)
check "restore removes a file that did not exist then" sh -c "printf '%s\n' \"\$1\" | tail -1 | grep -qx 'restored	3	removed' && [ ! -e src/new.txt ]" _ "$out"
check "restore brings back a file a turn removed" sh -c "'$turns' restore 2 README | tail -1 | grep -qx 'restored	2	written' && grep -qx keep README"
check "restore brings back a binary byte for byte" sh -c "'$turns' restore 2 bin.dat >/dev/null && cmp -s bin.dat '$work/snap-a/bin.dat'"
check "restore leaves an ignored file alone" sh -c "[ \$('$turns' restore 1 secret.log >/dev/null 2>&1; echo \$?) -eq 3 ] && [ -f secret.log ]"
check "restore leaves a build folder alone" sh -c "echo dep > node_modules/z && [ \$('$turns' restore 1 node_modules/z >/dev/null 2>&1; echo \$?) -eq 3 ] && [ -f node_modules/z ]"
check "restore refuses a folder" sh -c "[ \$('$turns' restore 1 src >/dev/null 2>&1; echo \$?) -eq 1 ] && [ -f src/a.txt ]"
check "restore takes a number and a path" sh -c "! '$turns' restore 1 2>/dev/null && ! '$turns' restore x src/a.txt 2>/dev/null && ! '$turns' restore 1 src/a.txt more 2>/dev/null && ! '$turns' restore 9 src/a.txt 2>/dev/null"
check "restore records no checkpoint" sh -c "[ \$('$turns' list | wc -l) -eq 3 ]"

# Rewind and redo. Put the tree back at turn C's end first.
"$turns" rewind 1 >/dev/null
check "rewind 1 sets newer changes aside and puts the newest checkpoint back" sh -c "diff -r -x node_modules -x secret.log '$work/snap-c' '$cc' >/dev/null && [ \$('$turns' list | wc -l) -eq 3 ]"
check "rewind 1 with nothing changed has nothing to do" sh -c "[ \$('$turns' rewind 1 >/dev/null 2>&1; echo \$?) -eq 3 ]"
echo late > src/late.txt
undone_before=$(shadow_git for-each-ref refs/rv/undone | wc -l)
out=$("$turns" rewind 3)
check "rewind goes back to a turn's end in one step" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -qx 'aside	1' && printf '%s\n' \"\$1\" | sed -n 2p | grep -q '^rewound	2	4	'" _ "$out"
check "the tree is exactly as turn A left it" same_as a
check "the dropped checkpoints are kept, the list is one turn" sh -c "[ \$('$turns' list | wc -l) -eq 1 ] && [ \$(git --git-dir='$RV_TURNS_DIR' for-each-ref refs/rv/undone | wc -l) -eq $((undone_before + 1)) ]"
check "rewind past the record fails" sh -c "[ \$('$turns' rewind 2 >/dev/null 2>&1; echo \$?) -eq 1 ] && ! '$turns' rewind 2>/dev/null"
out=$("$turns" redo)
check "redo after a rewind brings back every turn it took" sh -c "printf '%s\n' \"\$1\" | grep -q '^redone	2	4	'" _ "$out"
check "the tree is exactly as turn C left it" same_as c
check "the list has its three turns again" sh -c "[ \$('$turns' list | wc -l) -eq 3 ]"
check "redo again has nothing to redo" sh -c "[ \$('$turns' redo >/dev/null 2>&1; echo \$?) -eq 3 ]"
"$turns" undo >/dev/null
"$turns" undo >/dev/null
check "two undos leave turn A" same_as a
check "redo after undo brings back one turn" sh -c "'$turns' redo | grep -q '^redone	1	' && [ \$('$turns' list | wc -l) -eq 2 ]"
check "the tree is exactly as turn B left it" same_as b
echo dirty > src/dirty.txt
out=$("$turns" redo)
check "redo sets newer changes aside first, then brings back the next" sh -c "printf '%s\n' \"\$1\" | head -1 | grep -qx 'aside	1' && printf '%s\n' \"\$1\" | grep -q '^redone	1	1	src/a.txt\$'" _ "$out"
check "the tree is exactly as turn C left it again" same_as c
"$turns" undo >/dev/null
echo fresh > src/fresh.txt
"$turns" checkpoint turn
check "a turn recorded since leaves nothing to redo" sh -c "[ \$('$turns' redo >/dev/null 2>&1; echo \$?) -eq 3 ] && [ -f src/fresh.txt ]"
# Two kept checkpoints equally near and kept in the same second: no guess.
head_id=$(shadow_git rev-parse HEAD)
one=$(echo one | shadow_git commit-tree "$head_id^{tree}" -p "$head_id")
two=$(echo two | shadow_git commit-tree "$head_id^{tree}" -p "$head_id")
shadow_git update-ref refs/rv/undone/5-1 "$one"
shadow_git update-ref refs/rv/undone/5-2 "$two"
check "two equally recent redos fail closed" sh -c "[ \$('$turns' redo >/dev/null 2>&1; echo \$?) -eq 1 ] && [ \"\$(git --git-dir='$RV_TURNS_DIR' rev-parse HEAD)\" = '$head_id' ] && [ -f src/fresh.txt ]"
shadow_git update-ref -d refs/rv/undone/5-1
shadow_git update-ref -d refs/rv/undone/5-2

# A parent folder that became a link: restore never writes through it.
mkdir -p lnk
echo inside > lnk/f
"$turns" checkpoint turn
rm -r lnk
ln -s "$work/outside2" lnk
"$turns" checkpoint turn
check "restore refuses a path under a link" sh -c "[ \$('$turns' restore 1 lnk/f >/dev/null 2>&1; echo \$?) -eq 1 ] && grep -qx safe '$work/outside2/f' && [ -L lnk ]"
check "restore puts a link back as a link" sh -c "rm lnk && mkdir lnk && echo x > lnk/g && '$turns' checkpoint turn && rm -r lnk && '$turns' restore 1 lnk >/dev/null && [ -L lnk ] && grep -qx safe '$work/outside2/f'"
check "restore replaces a link at the name, never writes through it" sh -c "echo mine > own.txt && '$turns' checkpoint turn && echo theirs > own.txt && '$turns' checkpoint turn && rm own.txt && ln -s '$work/outside2/f' own.txt && '$turns' restore 1 own.txt >/dev/null && [ ! -L own.txt ] && grep -qx mine own.txt && grep -qx safe '$work/outside2/f'"
check "a seat with no record has nothing" sh -c "[ \$('$turns' --seat codex-2 diff now >/dev/null 2>&1; echo \$?) -eq 3 ]"

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
