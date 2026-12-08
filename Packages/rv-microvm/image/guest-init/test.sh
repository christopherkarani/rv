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
blkid /dev/vdb || mkfs.ext4 -q -L rv /dev/vdb
mount -t ext4 -o noatime /dev/vdb /rv/project
test -e /rv/project/.seeded && skip
mkdir -p /rv/project/tree
cp -a --no-preserve=ownership /run/rv/source/. /rv/project/tree/
chown -R rv:rv /rv/project/tree
sync
touch /rv/project/.seeded
mkdir -p /rv/project/tree /Users/me/app
mount --bind /rv/project/tree /Users/me/app
chown rv:rv /rv/project
mkdir -p /home/rv
blkid /dev/vdc || mkfs.ext4 -q -L rv /dev/vdc
mount -t ext4 -o noatime /dev/vdc /home/rv
chown rv:rv /home/rv
mkdir -p /rv/build
blkid /dev/vdd || mkfs.ext4 -q -L rv /dev/vdd
mount -t ext4 -o noatime /dev/vdd /rv/build
chown rv:rv /rv/build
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

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
