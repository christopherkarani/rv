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
check "an unknown verb fails" sh -c "! '$turns' redo 2>/dev/null"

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

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
