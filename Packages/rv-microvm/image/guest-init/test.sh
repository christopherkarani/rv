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
cp -a --no-preserve=ownership --remove-destination /run/rv/source/. /rv/project/tree/
chown -hR rv:rv /rv/project/tree
sync
touch /rv/project/.seeded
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

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
