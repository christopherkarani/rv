#!/bin/sh
# Dry-run tests for rv-box-init. Runs anywhere with a POSIX shell:
#   Packages/rv-microvm/image/guest-init/test.sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
init="$here/rv-box-init"
failures=0
check() {
    name=$1; shift
    if "$@"; then echo "ok   $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
}

mkdir -p "$work/sys/class/net/lo"
t=$(printf '\t')

# The plan BoxGuestPlan.steps renders for /Users/me/app, not yet seeded.
cat > "$work/plan" <<PLAN
no-nic
mount${t}/dev/vdb${t}/rv/project
seed${t}/run/rv/source${t}/rv/project/tree${t}/rv/project/.seeded
unmount${t}/run/rv/source
bind${t}/rv/project/tree${t}/Users/me/app
own${t}/rv/project
mount${t}/dev/vdc${t}/home/rv
own${t}/home/rv
mount${t}/dev/vdd${t}/rv/build
own${t}/rv/build
bind${t}/rv/build/node_modules${t}/Users/me/app/node_modules
PLAN

cat > "$work/expected" <<'OUT'
mkdir -p /rv/project
blkid -p /dev/vdb (2: mkfs.ext4 -q -L rv /dev/vdb)
mount -t ext4 -o noatime /dev/vdb /rv/project
test -e /rv/project/.seeded && skip
mkdir -p /rv/project/tree
cp -a --no-preserve=ownership --remove-destination /run/rv/source/* /rv/project/tree/ (each top entry but volume bookkeeping and skipped folders)
chown -hR rv:rv /rv/project/tree
record the sync state /rv/project/.rv-synced
sync
touch /rv/project/.seeded
umount /run/rv/source (while mountpoint)
mkdir -p /rv/project/tree /Users/me/app
mount --bind /rv/project/tree /Users/me/app
chown -h rv:rv /rv/project
mkdir -p /home/rv
blkid -p /dev/vdc (2: mkfs.ext4 -q -L rv /dev/vdc)
mount -t ext4 -o noatime /dev/vdc /home/rv
chown -h rv:rv /home/rv
mkdir -p /rv/build
blkid -p /dev/vdd (2: mkfs.ext4 -q -L rv /dev/vdd)
mount -t ext4 -o noatime /dev/vdd /rv/build
chown -h rv:rv /rv/build
mkdir -p /rv/build/node_modules /Users/me/app/node_modules
mount --bind /rv/build/node_modules /Users/me/app/node_modules
OUT

RV_BOX_INIT_DRY_RUN=1 RV_BOX_INIT_SYSFS="$work/sys" "$init" "$work/plan" > "$work/actual"
check "dry run renders the plan in order" diff -u "$work/expected" "$work/actual"

mkdir -p "$work/sys/class/net/eth0"
check "a network interface stops the box" sh -c "! RV_BOX_INIT_DRY_RUN=1 RV_BOX_INIT_SYSFS='$work/sys' '$init' '$work/plan' >/dev/null 2>&1"
rmdir "$work/sys/class/net/eth0"

printf 'mount\trelative\t/x\n' > "$work/bad1"
check "relative paths are refused" sh -c "! RV_BOX_INIT_DRY_RUN=1 '$init' '$work/bad1' >/dev/null 2>&1"
printf 'bind\t/a/../etc\t/x\n' > "$work/bad2"
check "dot-dot segments are refused" sh -c "! RV_BOX_INIT_DRY_RUN=1 '$init' '$work/bad2' >/dev/null 2>&1"
printf 'exec\t/bin/sh\n' > "$work/bad3"
check "unknown steps are refused" sh -c "! RV_BOX_INIT_DRY_RUN=1 '$init' '$work/bad3' >/dev/null 2>&1"
printf 'own\t/a\t/b\n' > "$work/bad4"
check "extra fields are refused" sh -c "! RV_BOX_INIT_DRY_RUN=1 '$init' '$work/bad4' >/dev/null 2>&1"
check "a missing plan is refused" sh -c "! '$init' '$work/none' >/dev/null 2>&1"
printf 'own\t/a//b\n' > "$work/bad5"
check "empty segments are refused" sh -c "! RV_BOX_INIT_DRY_RUN=1 '$init' '$work/bad5' >/dev/null 2>&1"

# Real runs (not dry) with the root-only tools stubbed: each stub logs
# its arguments; blkid exits with $FAKE_BLKID_EXIT.
stubs="$work/stubs"
mkdir -p "$stubs"
for tool in mount mountpoint mkfs.ext4 chown sync; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\n' "$tool" "$work/log" > "$stubs/$tool"
done
# Nothing is a mountpoint yet.
printf '#!/bin/sh\nexit 1\n' > "$stubs/mountpoint"
printf '#!/bin/sh\necho "blkid $*" >> "%s"\nexit "${FAKE_BLKID_EXIT:-0}"\n' "$work/log" > "$stubs/blkid"
chmod +x "$stubs"/*

root="$work/root"
mkdir -p "$root/build" "$root/project" "$root/etc"
printf 'mount\t/dev/vdd\t%s\n' "$root/build" > "$work/mount-plan"
: > "$work/log"
check "a disk with a signature is mounted, not formatted" sh -c \
    "FAKE_BLKID_EXIT=0 PATH='$stubs:$PATH' '$init' '$work/mount-plan' >/dev/null 2>&1 && ! grep -q mkfs '$work/log' && grep -q '^mount -t ext4' '$work/log'"
: > "$work/log"
check "a blank disk (blkid exit 2) is formatted" sh -c \
    "FAKE_BLKID_EXIT=2 PATH='$stubs:$PATH' '$init' '$work/mount-plan' >/dev/null 2>&1 && grep -q '^mkfs.ext4 -q -L rv /dev/vdd' '$work/log'"
for code in 1 4 8; do
    : > "$work/log"
    check "a disk blkid cannot read (exit $code) is never formatted" sh -c \
        "! FAKE_BLKID_EXIT=$code PATH='$stubs:$PATH' '$init' '$work/mount-plan' >/dev/null 2>&1 && ! grep -q -e mkfs -e '^mount' '$work/log'"
done

# A link planted on an agent-writable disk: as the bind source, as the
# bind target (node_modules in the project), under an own, a seed
# destination, and a mount directory. Nothing is mounted or chowned.
ln -s "$root/etc" "$root/build/node_modules"
ln -s "$root/etc" "$root/project/node_modules"
ln -s "$root/etc" "$root/project/linked-dir"
printf 'bind\t%s\t%s\n' "$root/build/node_modules" "$root/project/real-target" > "$work/link1"
printf 'bind\t%s\t%s\n' "$root/build/real-source" "$root/project/node_modules" > "$work/link2"
printf 'bind\t%s\t%s\n' "$root/build/real-source" "$root/project/linked-dir/bin" > "$work/link3"
printf 'own\t%s\n' "$root/project/linked-dir" > "$work/link4"
printf 'own\t%s\n' "$root/project/linked-dir/inner" > "$work/link5"
printf 'seed\t%s\t%s\t%s\n' "$root/build" "$root/project/linked-dir" "$root/marker" > "$work/link6"
printf 'mount\t/dev/vdd\t%s\n' "$root/project/linked-dir/disk" > "$work/link7"
for n in 1 2 3 4 5 6 7; do
    : > "$work/log"
    check "a symbolic link in a path is refused (case $n)" sh -c \
        "! PATH='$stubs:$PATH' RV_BOX_INIT_SYSFS='$work/sys' '$init' '$work/link$n' >/dev/null 2>&1 && ! grep -q -e '^mount' -e '^chown' -e '^mkfs' '$work/log'"
done
check "a refused path made nothing behind the link" sh -c "[ -z \"\$(ls -A '$root/etc')\" ]"

# The same steps without links run.
mkdir -p "$root/build/real-source"
printf 'bind\t%s\t%s\nown\t%s\n' "$root/build/real-source" "$root/project/real-target" "$root/project/real-target" > "$work/clean"
: > "$work/log"
check "paths without links are bound and owned" sh -c \
    "PATH='$stubs:$PATH' '$init' '$work/clean' >/dev/null 2>&1 && grep -q '^mount --bind' '$work/log' && grep -q '^chown -h rv:rv' '$work/log'"

# A reseed replaces a link left in the copy instead of writing through it.
mkdir -p "$root/source" "$root/seeded"
echo new > "$root/source/file"
echo keep > "$root/etc/passwd"
ln -s "$root/etc/passwd" "$root/seeded/file"
printf 'seed\t%s\t%s\t%s\n' "$root/source" "$root/seeded" "$root/seeded.marker" > "$work/reseed"
: > "$work/log"
check "a reseed replaces a planted file link, not its target" sh -c \
    "PATH='$stubs:$PATH' '$init' '$work/reseed' >/dev/null 2>&1 && [ ! -L '$root/seeded/file' ] && grep -q keep '$root/etc/passwd'"

# The Mac box volume's bookkeeping (.fseventsd: listed through the share,
# not readable) stays out of the copy; every other top entry, dotfiles
# included, comes along.
mkdir -p "$root/volume/.fseventsd" "$root/volume/src" "$root/volume-copy"
echo a > "$root/volume/.env.example"; echo b > "$root/volume/src/main"; echo c > "$root/volume/..odd"
chmod 000 "$root/volume/.fseventsd"
printf 'seed\t%s\t%s\t%s\n' "$root/volume" "$root/volume-copy" "$root/volume.marker" > "$work/volume"
: > "$work/log"
check "a seed leaves out the volume's .fseventsd and copies the rest" sh -c \
    "PATH='$stubs:$PATH' '$init' '$work/volume' >/dev/null 2>&1 && [ ! -e '$root/volume-copy/.fseventsd' ] && [ -f '$root/volume-copy/.env.example' ] && [ -f '$root/volume-copy/src/main' ] && [ -f '$root/volume-copy/..odd' ] && [ -e '$root/volume.marker' ]"
chmod 755 "$root/volume/.fseventsd"

# The seed source is unmounted after the seed (and after a skipped one):
# mountpoint answers yes until umount ran.
printf '#!/bin/sh\n[ -e "%s" ]\n' "$work/mounted" > "$stubs/mountpoint"
printf '#!/bin/sh\necho "umount $*" >> "%s"\nrm -f "%s"\n' "$work/log" "$work/mounted" > "$stubs/umount"
chmod +x "$stubs/mountpoint" "$stubs/umount"
printf 'unmount\t%s\n' "$root/source" > "$work/unmount-plan"
: > "$work/log"; touch "$work/mounted"
check "the seed source share is unmounted" sh -c \
    "PATH='$stubs:$PATH' '$init' '$work/unmount-plan' >/dev/null 2>&1 && grep -q '^umount $root/source' '$work/log' && [ ! -e '$work/mounted' ]"
printf '#!/bin/sh\nexit 1\n' > "$stubs/umount"
: > "$work/log"; touch "$work/mounted"
check "a share that will not unmount stops the box" sh -c \
    "! PATH='$stubs:$PATH' '$init' '$work/unmount-plan' >/dev/null 2>&1"
rm -f "$work/mounted"
printf 'unmount\t%s\t/x\n' "$root/source" > "$work/bad6"
check "unmount takes one field" sh -c "! RV_BOX_INIT_DRY_RUN=1 '$init' '$work/bad6' >/dev/null 2>&1"

# Live folder: every boot after the first brings what changed in the
# folder (the share) into the box's tree. Needs GNU find and sha256sum,
# as the guest has.
if find "$work" -maxdepth 0 -printf '' >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1; then
    live="$work/live"
    mac="$live/mac"; box="$live/tree"; outside="$live/outside"
    mkdir -p "$mac/src" "$mac/olddir" "$mac/ld" "$mac/node_modules/pkg" "$outside"
    echo one > "$mac/a.txt"; echo m > "$mac/src/main"; echo 'KEY=old' > "$mac/.env"
    echo g > "$mac/gone.txt"; echo x > "$mac/olddir/x"; echo f > "$mac/ld/f"; echo p > "$mac/node_modules/pkg/i"
    ln -s a.txt "$mac/link"
    printf 'seed\t%s\t%s\t%s\n' "$mac" "$box" "$live/.seeded" > "$work/live-seed"
    printf 'refresh\t%s\t%s\t%s\n' "$mac" "$box" "$live/.rv-synced" > "$work/live-refresh"
    PATH="$stubs:$PATH" "$init" "$work/live-seed" > "$work/live-out" 2>&1
    check "a seed records the sync state" sh -c "grep -q '^a.txt${t}f${t}f:' '$live/.rv-synced' && [ -e '$live/.seeded' ]"
    check "a seed leaves the skipped folders out" sh -c "[ ! -e '$box/node_modules' ] && [ -L '$box/link' ]"
    # Changes on the Mac, in the box, and on both sides.
    echo 'KEY=new' > "$mac/.env"; echo new > "$mac/new.txt"; rm "$mac/gone.txt"
    mkdir -p "$mac/sub/node_modules"; echo q > "$mac/sub/node_modules/q"; echo s > "$mac/sub/kept"
    echo mac-two > "$mac/a.txt"; echo box-two > "$box/a.txt"
    echo m2 > "$mac/src/main"; echo m2 > "$box/src/main"
    echo mine > "$box/mine.txt"
    rm -r "$mac/olddir"; echo boxfile > "$box/olddir/boxfile"
    rm -r "$box/ld"; ln -s "$outside" "$box/ld"; echo f2 > "$mac/ld/f"
    : > "$work/log"
    PATH="$stubs:$PATH" "$init" "$work/live-refresh" > "$work/live-out" 2> "$work/live-err"
    check "a refresh brings a changed .env" grep -q 'KEY=new' "$box/.env"
    check "a refresh brings a new file and its new folder" sh -c "grep -q new '$box/new.txt' && grep -q s '$box/sub/kept'"
    check "a refresh never copies a skipped folder" sh -c "[ ! -e '$box/sub/node_modules' ]"
    check "a name deleted on the Mac goes from the box" sh -c "[ ! -e '$box/gone.txt' ]"
    check "a name changed on both sides stays the box's" grep -q box-two "$box/a.txt"
    check "the box's version is named in one line" grep -q "^rv: kept the box's own version of a.txt" "$work/live-out"
    check "the same bytes on both sides are no conflict" sh -c "! grep -q 'src/main' '$work/live-out' && grep -q m2 '$box/src/main'"
    check "a file only the box has stays" grep -q mine "$box/mine.txt"
    check "a folder deleted on the Mac keeps what the box made in it" sh -c "[ -f '$box/olddir/boxfile' ] && [ ! -e '$box/olddir/x' ]"
    check "nothing is written behind a link the box planted" sh -c "[ -z \"\$(ls -A '$outside')\" ] && [ -L '$box/ld' ]"
    check "a refresh says what it brought" grep -q "^rv: brought your folder's changes into the box (4 updated, 2 removed)" "$work/live-out"
    check "written names go to the guest user" grep -q "^chown -h rv:rv $box/.env" "$work/log"
    PATH="$stubs:$PATH" "$init" "$work/live-refresh" > "$work/live-out" 2>&1
    check "a refresh with nothing new says nothing" sh -c "[ ! -s '$work/live-out' ]"
    echo new2 > "$mac/new.txt"; echo mac-three > "$mac/a.txt"
    PATH="$stubs:$PATH" "$init" "$work/live-refresh" > "$work/live-out" 2>&1
    check "a file taken from the Mac follows its next change" grep -q new2 "$box/new.txt"
    check "a both-changed file stays the box's at the Mac's next change" sh -c "grep -q box-two '$box/a.txt' && grep -q 'a.txt' '$work/live-out'"
    # A box seeded by an older guest init has no state: only what the
    # box lacks comes in, and what differs stays the box's.
    rm "$live/.rv-synced"; echo stale > "$box/.env"; rm "$box/new.txt"
    PATH="$stubs:$PATH" "$init" "$work/live-refresh" > "$work/live-out" 2>&1
    check "without a state, a missing file comes in" grep -q new2 "$box/new.txt"
    check "without a state, a differing file stays the box's" sh -c "grep -q stale '$box/.env' && grep -q '.env' '$work/live-out'"
    # A copy that fails leaves the old file whole, stops the box, and the
    # next refresh tries it again; names that did come in are recorded.
    fmac="$live/fmac"; fbox="$live/f/tree"; mkdir -p "$fmac" "$live/f" "$work/failing"
    echo old > "$fmac/a.txt"; echo old > "$fmac/b.txt"; echo old > "$fmac/gone.txt"
    printf 'seed\t%s\t%s\t%s\n' "$fmac" "$fbox" "$live/f/.seeded" > "$work/fail-seed"
    printf 'refresh\t%s\t%s\t%s\n' "$fmac" "$fbox" "$live/f/.rv-synced" > "$work/fail-refresh"
    PATH="$stubs:$PATH" "$init" "$work/fail-seed" >/dev/null 2>&1
    printf '#!/bin/sh\nfor last; do :; done\ncase "$*" in */a.txt*|*/c.txt*) printf abc > "$last"; exit 1 ;; esac\nexec "%s" "$@"\n' \
        "$(command -v cp)" > "$work/failing/cp"
    printf '#!/bin/sh\ncase "$*" in */gone.txt*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v rm)" > "$work/failing/rm"
    chmod +x "$work/failing"/*
    echo newer > "$fmac/a.txt"; echo newer > "$fmac/b.txt"; echo newer > "$fmac/c.txt"; rm "$fmac/gone.txt"
    check "a copy that fails stops the box and names the files" sh -c \
        "! PATH='$work/failing:$stubs:$PATH' '$init' '$work/fail-refresh' > '$work/live-out' 2>&1 && grep -q 'could not bring .* a.txt, c.txt, gone.txt into the box' '$work/live-out'"
    check "a copy that fails leaves no cut-off file" sh -c \
        "grep -qx old '$fbox/a.txt' && grep -qx newer '$fbox/b.txt' && [ ! -e '$fbox/c.txt' ] && [ ! -e '$live/f/.rv-incoming' ]"
    echo newest > "$fmac/b.txt"
    PATH="$stubs:$PATH" "$init" "$work/fail-refresh" > "$work/live-out" 2>&1
    check "the next refresh brings what failed" sh -c \
        "grep -qx newer '$fbox/a.txt' && grep -qx newest '$fbox/b.txt' && grep -qx newer '$fbox/c.txt' && [ ! -e '$fbox/gone.txt' ] && ! grep -q 'kept the box' '$work/live-out'"
    rm -r "$fbox"
    check "a tree the disk lost is not left half copied" sh -c \
        "! PATH='$work/failing:$stubs:$PATH' '$init' '$work/fail-refresh' >/dev/null 2>&1 && [ ! -e '$fbox' ] && PATH='$stubs:$PATH' '$init' '$work/fail-refresh' >/dev/null 2>&1 && grep -qx newer '$fbox/a.txt' && grep -q '^a.txt' '$live/f/.rv-synced'"
    # A folder the Mac made a file gives way only when it is empty.
    mkdir "$fmac/dir" "$fmac/full"; PATH="$stubs:$PATH" "$init" "$work/fail-refresh" >/dev/null 2>&1
    echo mine > "$fbox/full/mine"; rmdir "$fmac/dir" "$fmac/full"; echo file > "$fmac/dir"; echo file > "$fmac/full"
    PATH="$stubs:$PATH" "$init" "$work/fail-refresh" > "$work/live-out" 2>&1
    check "a folder the Mac made a file gives way only when empty" sh -c \
        "grep -qx file '$fbox/dir' && grep -qx mine '$fbox/full/mine' && grep -q 'own version of full,' '$work/live-out'"
    check "a refresh refuses a linked state file" sh -c "ln -s '$outside/x' '$live/linked-state' && printf 'refresh\t%s\t%s\t%s\n' '$mac' '$box' '$live/linked-state' > '$work/live-bad' && ! PATH='$stubs:$PATH' '$init' '$work/live-bad' >/dev/null 2>&1 && [ ! -e '$outside/x' ]"
    # A new file in a folder the box deleted: the folder is made again,
    # the guest user's (not root's).
    rm -r "$box/src"; echo n > "$mac/src/n.txt"
    : > "$work/log"
    PATH="$stubs:$PATH" "$init" "$work/live-refresh" > "$work/live-out" 2>&1
    check "a folder made for a new file goes to the guest user" sh -c \
        "grep -q n '$box/src/n.txt' && grep -qx 'chown -h rv:rv $box/src' '$work/log'"
    # Git history moves as a whole.
    gmac="$live/gmac"; gbox="$live/gbox"
    mkdir -p "$gmac/.git/refs/heads" "$gmac/.git/objects" "$gmac/.git/worktrees/mac-wt"
    echo 'ref: refs/heads/main' > "$gmac/.git/HEAD"; echo c1 > "$gmac/.git/refs/heads/main"
    echo i1 > "$gmac/.git/index"; echo o1 > "$gmac/.git/objects/o1"; echo wt > "$gmac/.git/worktrees/mac-wt/gitdir"
    printf 'seed\t%s\t%s\t%s\n' "$gmac" "$gbox" "$live/g.seeded" > "$work/git-seed"
    printf 'refresh\t%s\t%s\t%s\n' "$gmac" "$gbox" "$live/.rv-synced" > "$work/git-refresh"
    rm -f "$live/.rv-synced"
    PATH="$stubs:$PATH" "$init" "$work/git-seed" >/dev/null 2>&1
    rm -r "$gbox/.git/worktrees"
    echo c2 > "$gmac/.git/refs/heads/main"; echo o2 > "$gmac/.git/objects/o2"; echo i2 > "$gmac/.git/index"
    echo box-index > "$gbox/.git/index"
    PATH="$stubs:$PATH" "$init" "$work/git-refresh" > "$work/git-out" 2>&1
    check "the Mac's commits come in when the box made none" sh -c \
        "grep -q c2 '$gbox/.git/refs/heads/main' && [ -f '$gbox/.git/objects/o2' ] && grep -q i2 '$gbox/.git/index' && ! grep -q 'git history' '$work/git-out'"
    check "a refresh leaves .git/worktrees out" sh -c "[ ! -e '$gbox/.git/worktrees' ]"
    echo c3 > "$gmac/.git/refs/heads/main"; echo o3 > "$gmac/.git/objects/o3"
    echo box-c > "$gbox/.git/refs/heads/main"
    PATH="$stubs:$PATH" "$init" "$work/git-refresh" > "$work/git-out" 2>&1
    check "a box with its own commits keeps its .git whole" sh -c \
        "grep -q box-c '$gbox/.git/refs/heads/main' && [ ! -e '$gbox/.git/objects/o3' ] && grep -q '^rv: kept the box.s own git history' '$work/git-out'"
    # While the box keeps its own history, the folder's other changes wait
    # with it; a git name both sides hold alike is recorded, not kept.
    echo w2 > "$gmac/work.txt"
    echo same > "$gmac/.git/objects/o4"; echo same > "$gbox/.git/objects/o4"
    PATH="$stubs:$PATH" "$init" "$work/git-refresh" > "$work/git-out" 2>&1
    check "a box with its own history holds the folder's file changes too" sh -c \
        "[ ! -e '$gbox/work.txt' ] && [ \$(grep -c . '$work/git-out') = 1 ] && grep -q 'kept the box.s own git history.*1 other changes wait' '$work/git-out'"
    check "a git name the same on both sides is recorded, not kept" \
        awk -F "$t" '$1 == ".git/objects/o4" && $4 != "-" { found = 1 } END { exit !found }' "$live/.rv-synced"
    # The Mac caught up with the box: the refs match, so git follows the
    # Mac again and what waited comes in. rv's seat refs never count.
    echo box-c > "$gmac/.git/refs/heads/main"
    mkdir -p "$gbox/.git/refs/heads/rv"; echo s1 > "$gbox/.git/refs/heads/rv/codex-1"
    echo 'aa refs/tags/v1' > "$gmac/.git/packed-refs"
    printf 'aa refs/tags/v1\nab refs/heads/rv/codex-1\n' > "$gbox/.git/packed-refs"
    PATH="$stubs:$PATH" "$init" "$work/git-refresh" > "$work/git-out" 2>&1
    check "matching refs clear the box's own history and bring what waited" sh -c \
        "grep -q w2 '$gbox/work.txt' && [ -f '$gbox/.git/objects/o3' ] && ! grep -q 'git history' '$work/git-out'"
    check "rv's seat refs stay in the box and do not count" sh -c \
        "grep -q s1 '$gbox/.git/refs/heads/rv/codex-1' && grep -q 'refs/heads/rv/codex-1' '$gbox/.git/packed-refs'"
    echo c5 > "$gmac/.git/refs/heads/main"
    PATH="$stubs:$PATH" "$init" "$work/git-refresh" > "$work/git-out" 2>&1
    check "after the refs matched, the Mac's next commit comes in" sh -c \
        "grep -q c5 '$gbox/.git/refs/heads/main' && ! grep -q 'git history' '$work/git-out'"
    check "a dry run names the refresh" sh -c "RV_BOX_INIT_DRY_RUN=1 '$init' '$work/live-refresh' | grep -q '^refresh $box from $mac'"
else
    echo "skip live folder real runs (no GNU find or sha256sum)"
fi

# --home: the box home files rv staged for one launch. Run as the guest
# user; as root here, drop to nobody exactly as the guest drops to rv.
as_user=
if [ "$(id -u)" = 0 ]; then
    if command -v setpriv >/dev/null 2>&1 && id nobody >/dev/null 2>&1; then
        as_user=nobody
    else
        as_user=skip
    fi
fi
if [ "$as_user" = skip ]; then
    echo "skip --home real runs (root without setpriv)"
else
    chmod 755 "$work"
    stage="$work/stage"
    home="$work/home"
    mkdir -p "$stage/owned/.codex" "$stage/copied/.claude" "$home/.claude" "$home/.codex" "$work/outside"
    echo '{"tokens":"rvph_new"}' > "$stage/owned/.codex/auth.json"
    echo '[http]' > "$stage/owned/.gitconfig"
    echo '{"from":"mac"}' > "$stage/copied/.claude/settings.json"
    echo '{"theme":"mac"}' > "$stage/copied/.claude/theme.json"
    mkdir -p "$stage/copied/.claude/agents"
    echo 'agent' > "$stage/copied/.claude/agents/a.md"
    echo '{"tokens":"rvph_old"}' > "$home/.codex/auth.json"
    echo '{"from":"box"}' > "$home/.claude/settings.json"
    echo keep > "$work/outside/gitconfig"
    ln -s "$work/outside/gitconfig" "$home/.gitconfig"
    chmod -R a+rX "$stage"
    [ -n "$as_user" ] && chown -R "$as_user" "$home" "$work/outside"
    RV_BOX_USER=${as_user:-$(id -un)} "$init" --home "$stage" "$home" 2> "$work/home-err" || echo "home copy exited $?" >> "$work/home-err"
    check "an rv-managed stand-in replaces the old one" grep -q rvph_new "$home/.codex/auth.json"
    check "a setting the agent changed in the box is kept" grep -q box "$home/.claude/settings.json"
    check "a setting the box lacks is copied, folders made" sh -c "grep -q mac '$home/.claude/theme.json' && [ -f '$home/.claude/agents/a.md' ]"
    check "a home link is not followed, even for a managed file" sh -c "[ -L '$home/.gitconfig' ] && grep -q keep '$work/outside/gitconfig'"
    check "copied files are owner-only" sh -c "[ \"\$(stat -c %a '$home/.claude/theme.json' 2>/dev/null || stat -f %Lp '$home/.claude/theme.json')\" = 600 ]"
    if [ -n "$as_user" ]; then
        check "files belong to the guest user" sh -c "[ \"\$(stat -c %U '$home/.codex/auth.json')\" = '$as_user' ]"
    fi
    # Second launch: the Mac changed theme.json and agents/a.md; the agent
    # changed a.md in the box. The untouched one follows the Mac.
    echo '{"theme":"mac2"}' > "$stage/copied/.claude/theme.json"
    echo 'agent v2' > "$stage/copied/.claude/agents/a.md"
    echo 'mine' > "$home/.claude/agents/a.md"
    chmod -R a+rX "$stage"
    RV_BOX_USER=${as_user:-$(id -un)} "$init" --home "$stage" "$home" 2>> "$work/home-err" || echo "home copy exited $?" >> "$work/home-err"
    check "a copied file the agent left alone follows the Mac" grep -q mac2 "$home/.claude/theme.json"
    check "a copied file the agent changed stays the agent's" grep -q mine "$home/.claude/agents/a.md"
    check "a file rv never copied stays the agent's" grep -q box "$home/.claude/settings.json"
    check "the manifest is owner-only and names what rv copied" sh -c "grep -q '.claude/theme.json' '$home/.cache/rv/home-manifest' && [ \"\$(stat -c %a '$home/.cache/rv/home-manifest' 2>/dev/null || stat -f %Lp '$home/.cache/rv/home-manifest')\" = 600 ]"
    # Third launch, nothing changed on the Mac: the agent's edit still wins.
    RV_BOX_USER=${as_user:-$(id -un)} "$init" --home "$stage" "$home" 2>> "$work/home-err" || true
    check "the agent's change survives the next launch" grep -q mine "$home/.claude/agents/a.md"
    rm "$home/.gitconfig"
    ln -s "$work/outside" "$home/.config"
    mkdir -p "$stage/owned/.config/gh"
    echo 'hosts' > "$stage/owned/.config/gh/hosts.yml"
    chmod -R a+rX "$stage"
    RV_BOX_USER=${as_user:-$(id -un)} "$init" --home "$stage" "$home" 2>/dev/null || true
    check "nothing is written behind a linked home folder" sh -c "[ ! -e '$work/outside/gh' ] && grep -q '\[http\]' '$home/.gitconfig'"
fi
guest=$( [ "$as_user" = skip ] && echo rv || echo "${as_user:-$(id -un)}" )
check "--home refuses a missing stage" sh -c "! RV_BOX_USER=$guest '$init' --home '$work/none' '$work' >/dev/null 2>&1 && ! RV_BOX_USER=$guest RV_BOX_INIT_DRY_RUN=1 '$init' --home '$work/none' '$work' 2>/dev/null | grep -q -v setpriv"
check "--home takes exactly two paths" sh -c "! '$init' --home '$work' >/dev/null 2>&1"
if [ "$(id -u)" = 0 ]; then
    check "--home as root drops to the guest user" sh -c \
        "RV_BOX_INIT_DRY_RUN=1 '$init' --home /run/rv/home-stage/abc /home/rv | grep -q '^setpriv --reuid=rv --regid=rv --init-groups .* --home /run/rv/home-stage/abc /home/rv'"
    check "--home never copies as root" sh -c "! RV_BOX_USER=root '$init' --home '$work' '$work' >/dev/null 2>&1"
fi

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
