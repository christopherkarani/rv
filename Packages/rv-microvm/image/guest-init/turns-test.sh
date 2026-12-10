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
tree=$RV_TURNS_TREE
mkdir -p "$tree/src" "$tree/node_modules/pkg" "$tree/.git"
echo one > "$tree/src/a.txt"
echo keep > "$tree/README"
echo dep > "$tree/node_modules/pkg/index.js"
echo '[core]' > "$tree/.git/config"
echo 'secret.log' > "$tree/.gitignore"
printf 'a\r\nb\r\n' > "$tree/crlf.txt"
echo '* text=auto eol=lf' > "$tree/.gitattributes"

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

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
