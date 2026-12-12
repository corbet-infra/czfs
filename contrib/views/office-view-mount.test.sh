#!/usr/bin/env bash
# The behaviour of office-view-mount.sh against stubs of zfs, findmnt, mountpoint, mount, umount and stat (install, rmdir, grep
# and flock are the real ones). A mount is a flag file: $FIX/m/<target with / as %> holds the mount's VFS options, and the owner
# a mounted view shows is $FIX/owner. Not covered here: the `zfs mount -a` repair under /run/nixstorage (it needs /run; the
# deployment's VM check covers it).
#   usage: office-view-mount.test.sh [SCRIPT]       (default: the script next to this file)
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=${1:-$here/office-view-mount.sh}
root=$(mktemp -d)
rmtree() { [ ! -e "$1" ] || find "$1" -delete; }
trap 'rmtree "$root"' EXIT
bin=$root/bin
mkdir -p "$bin"

fail() { echo "FAIL: $*" >&2; exit 1; }
has() { grep -qF -- "$2" "$1" || { echo "--- $1:" >&2; cat "$1" >&2; fail "expected in $1: $2"; }; }
hasnt() { if grep -qF -- "$2" "$1"; then echo "--- $1:" >&2; cat "$1" >&2; fail "unexpected in $1: $2"; fi; }

# shellcheck disable=SC2016 # the stub text is written as it is, expanded when the stub runs
stub() { printf '#!%s\nm() { echo "$FIX/m/${1//\\//%%}"; }\n' "$BASH" > "$bin/$1"; cat >> "$bin/$1"; chmod +x "$bin/$1"; } # no /usr/bin/env in a sandbox
# findmnt ... --output SOURCE|FSTYPE --mountpoint P: the dataset mounted at the source ($FIX/src-dataset, $FIX/src-fstype)
# findmnt --noheadings --output VFS-OPTIONS --target T: the options of the mount at T
stub findmnt <<'S'
printf 'findmnt %s\n' "$*" >> "$CALLS"
case "$*" in
  *"--output SOURCE --mountpoint"*) cat "$FIX/src-dataset" ;;
  *"--output FSTYPE --mountpoint"*) cat "$FIX/src-fstype" ;;
  *"--output VFS-OPTIONS --target"*) f=$(m "${!#}"); [ -e "$f" ] && cat "$f" ;;
  *) echo "stub findmnt: unexpected: $*" >&2; exit 2 ;;
esac
S
stub zfs <<'S'
printf 'zfs %s\n' "$*" >> "$CALLS"
case "$*" in
  "get -H -o value mounted "*) cat "$FIX/zfs-mounted" ;;
  "get -H -o value mountpoint "*) cat "$FIX/zfs-mountpoint" ;;
  "mount -a") ;;
  *) echo "stub zfs: unexpected: $*" >&2; exit 2 ;;
esac
S
stub mountpoint <<'S'
[ "$1" = --quiet ] && [ -e "$(m "$2")" ]
S
stub mount <<'S'
printf 'mount %s\n' "$*" >> "$CALLS"
[ "${MOUNT_RC:-0}" = 0 ] || exit "$MOUNT_RC"
printf '%s\n' "${MOUNT_OPTS:-rw,relatime,idmapped}" > "$(m "${!#}")"
S
stub umount <<'S'
printf 'umount %s\n' "$*" >> "$CALLS"
rm "$(m "$1")"
S
# stat --format %u:%g T: the view's owner while T is mounted
stub stat <<'S'
[ "$1" = "--format" ] && [ "$2" = "%u:%g" ] || { echo "stub stat: unexpected: $*" >&2; exit 2; }
if [ -e "$(m "$3")" ]; then cat "$FIX/owner"; else echo 0:0; fi
S

fixture() {
  FIX=$root/fix; rmtree "$FIX"; rmtree "$root/views"; mkdir -p "$FIX/m" "$root/views"
  echo tank/office > "$FIX/src-dataset"; echo zfs > "$FIX/src-fstype"
  echo yes > "$FIX/zfs-mounted"; echo /tank/office > "$FIX/zfs-mountpoint"
  echo 33:33 > "$FIX/owner"
  target=$root/views/app
}
n=0
run() {
  n=$((n + 1)); c=$root/case$n; mkdir -p "$c"; out=$c/out; err=$c/err; calls=$c/calls; : > "$calls"
  set +e
  env PATH="$bin:$PATH" FIX="$FIX" CALLS="$calls" bash "$script" "$@" > "$out" 2> "$err"
  rc=$?
  set -e
}
expect_rc() { [ "$rc" = "$1" ] || { cat "$err" >&2; fail "case $n: exit $rc, expected $1"; }; }
up() { run up tank/office /tank/office "$target" 1000 1000 33 33; }
mounted() { [ -e "$FIX/m/${target//\//%}" ]; }

# 1. a fresh view: bind with both maps, idmapped, the view's owner; the mountpoint stays
fixture; up; expect_rc 0
has "$calls" "mount --bind --map-users 1000:33:1 --map-groups 1000:33:1 /tank/office $target"
if ! mounted || [ ! -d "$target" ]; then fail "case $n: view not up"; fi
hasnt "$calls" "zfs mount -a"
# 2. already up and right: nothing to do
up; expect_rc 0
hasnt "$calls" "mount --bind"
# 3. mounted but not idmapped: refused, the mount is left as it is
fixture; mkdir -p "$target"; echo rw,relatime > "$FIX/m/${target//\//%}"; up; expect_rc 1
has "$err" "office view target is mounted but not idmapped: $target"
# 4. mounted and idmapped, the wrong owner: refused
fixture; mkdir -p "$target"; echo rw,idmapped > "$FIX/m/${target//\//%}"; echo 0:0 > "$FIX/owner"; up; expect_rc 1
has "$err" "office view exposes the wrong owner: $target"
# 5. the dataset says it is not mounted: refused before any mountpoint is made
fixture; echo no > "$FIX/zfs-mounted"; up; expect_rc 1
has "$err" "office view dataset reports itself unmounted: tank/office"
[ ! -e "$target" ] || fail "case $n: mountpoint created"
# 6. the dataset's mountpoint is not SOURCE: refused
fixture; echo /elsewhere > "$FIX/zfs-mountpoint"; up; expect_rc 1
has "$err" "office view dataset has the wrong mountpoint: tank/office (expected /tank/office)"
# 7. the bind fails: the script fails and the empty mountpoint is removed
fixture; MOUNT_RC=32 up; expect_rc 32
[ ! -e "$target" ] || fail "case $n: empty mountpoint left behind"
# 8. the bind succeeds without the idmapped flag: refused, the mount stays (it is not empty)
fixture; MOUNT_OPTS=rw,relatime up; expect_rc 1
has "$err" "office view mount did not acquire the idmapped flag: $target"
mounted || fail "case $n: mount removed"
# 9. down: unmount and remove the mountpoint
fixture; up; expect_rc 0; run down "$target"; expect_rc 0
has "$calls" "umount $target"
if [ -e "$target" ] || mounted; then fail "case $n: view not down"; fi
# 10. down of a view that is not mounted: a leftover empty directory goes, no umount
fixture; mkdir -p "$target"; run down "$target"; expect_rc 0
hasnt "$calls" "umount"
[ ! -e "$target" ] || fail "case $n: leftover directory"
# 11. usage
fixture; run up tank/office; expect_rc 2; has "$err" "usage: "
run down; expect_rc 2
run sideways; expect_rc 2; has "$err" "<up|down>"

echo "office-view-mount.test.sh: $n cases passed"
