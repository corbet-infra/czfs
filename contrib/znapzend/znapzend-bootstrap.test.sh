#!/usr/bin/env bash
# The behaviour of znapzend-bootstrap.sh against a stub `zfs` and a stub `curl` (the stubs keep datasets, their types, properties and
# snapshots as files; every write is logged). Cases: a new zvol must not end the run and gets no canmount,
# the seed base (a snapshot named by the plan's tsformat, never a hand-made one such as golden-v3), isolation of failures, the budget,
# the verdict pushed to gatus, and the DECLARED destinations of the plan manifest (a renamed mirror is never seeded again at its old path).
#   usage: znapzend-bootstrap.test.sh [SCRIPT]       (default: the script next to this file)
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=${1:-$here/znapzend-bootstrap.sh}
root=$(mktemp -d)
rmtree() { [ ! -e "$1" ] || find "$1" -delete; }
trap 'rmtree "$root"' EXIT
bin=$root/bin
mkdir -p "$bin"

fail() { echo "FAIL: $*" >&2; exit 1; }
# `-F --`: the text is searched literally and can start with a dash
has() { grep -qF -- "$2" "$1" || { echo "--- $1:" >&2; cat "$1" >&2; fail "expected in $1: $2"; }; }
hasnt() { if grep -qF -- "$2" "$1"; then echo "--- $1:" >&2; cat "$1" >&2; fail "unexpected in $1: $2"; fi; }

# ── stub zfs: state = $STATE/<dataset with / as %>/{type,snaps,props/<name>}; writes are appended to $STATE.log ──────────────────────
printf '#!%s\n' "$BASH" > "$bin/zfs" # the build sandbox has no /usr/bin/env
cat >> "$bin/zfs" <<'EOF'
set -u
d() { echo "$STATE/${1//\//%}"; }
exists() { [ -d "$(d "$1")" ]; }
cmd=$1; shift
case $cmd in
  get)
    case "$*" in
      "-s local -Ho name,value org.znapzend:enabled -r srcpool")
        for dir in "$STATE"/*/; do
          [ -e "${dir}props/org.znapzend:enabled" ] || continue
          n=$(basename "$dir"); printf '%s\t%s\n' "${n//%//}" "$(cat "${dir}props/org.znapzend:enabled")"
        done | sort ;;
      "-Ho value type "*) exists "$4" || { echo "cannot open '$4': dataset does not exist" >&2; exit 1; }; cat "$(d "$4")/type" ;;
      "-Ho value "*) # PROP DATASET
        if [ -e "$(d "$4")/props/$3" ]; then cat "$(d "$4")/props/$3"; else echo "-"; fi ;;
      *) echo "stub zfs: unexpected get $*" >&2; exit 2 ;;
    esac ;;
  list)
    case "$*" in
      "-H -o name -r "*) # -H -o name -r ROOT: the root first, then its descendants
        exists "$5" || exit 1
        for dir in "$STATE"/*/; do
          n=$(basename "$dir"); n=${n//%//}
          case "$n" in "$5"|"$5"/*) echo "$n";; esac
        done | sort ;;
      "-H -o name "*) exists "$4" || { echo "cannot open '$4': dataset does not exist" >&2; exit 1; }; echo "$4" ;; # -H -o name DATASET
      "-t snapshot -H -o name,creation -p -d 1 "*)
        ds=${9}; exists "$ds" || exit 1
        [ -e "$(d "$ds")/snaps" ] || exit 0
        while IFS=$'\t' read -r s t; do printf '%s@%s\t%s\n' "$ds" "$s" "$t"; done < "$(d "$ds")/snaps" ;;
      *) echo "stub zfs: unexpected list $*" >&2; exit 2 ;;
    esac ;;
  snapshot)
    ds=${1%@*}; s=${1#*@}
    [ -z "${STUB_FAIL_SNAPSHOT:-}" ] || { echo "cannot create snapshot '$1': out of space" >&2; exit 1; }
    printf '%s\t%s\n' "$s" "$(date +%s)" >> "$(d "$ds")/snaps"
    echo "snapshot $1" >> "$STATE.log" ;;
  send)
    ds=${1%@*}; printf 'STREAM\t%s\t%s\n' "$1" "$(cat "$(d "$ds")/type")" ;;
  receive)
    [ "$1" = "-u" ] || { echo "stub zfs: receive without -u" >&2; exit 2; }
    read -r _ snap type
    case " ${STUB_FAIL_RECV:-} " in *" $2 "*) echo "cannot receive new filesystem stream: out of space" >&2; exit 1;; esac
    exists "$(dirname "$2")" || { echo "cannot receive new filesystem stream: destination '$(dirname "$2")' does not exist" >&2; exit 1; }
    mkdir -p "$(d "$2")/props"; echo "$type" > "$(d "$2")/type"
    printf '%s\t%s\n' "${snap#*@}" "$(date +%s)" > "$(d "$2")/snaps"
    echo "receive $2 from $snap" >> "$STATE.log" ;;
  set)
    # exactly what the real zfs does for a volume: canmount does not exist there
    [ "$1" = "canmount=noauto" ] || { echo "stub zfs: unexpected set $*" >&2; exit 2; }
    if [ "$(cat "$(d "$2")/type")" = volume ]; then
      echo "cannot set property for '$2': 'canmount' does not apply to datasets of this type" >&2; echo "set-on-volume $2" >> "$STATE.log"; exit 1
    fi
    case " ${STUB_FAIL_SET:-} " in *" $2 "*) echo "cannot set property for '$2': dataset is busy" >&2; exit 1;; esac
    echo noauto > "$(d "$2")/props/canmount"; echo "set canmount=noauto $2" >> "$STATE.log" ;;
  *) echo "stub zfs: unexpected $cmd $*" >&2; exit 2 ;;
esac
EOF
chmod +x "$bin/zfs"

printf '#!%s\n' "$BASH" > "$bin/curl"
cat >> "$bin/curl" <<'EOF'
for last; do :; done
[ -z "${STUB_CURL_FAIL:-}" ] || exit 22
echo "$last" >> "$STATE.pushes"
EOF
chmod +x "$bin/curl"

# ── a world: three plan roots, two zvols between the filesystems (the order of the seeds is shallowest first, then by name) ──────────
now=$(date +%s)
mkds() { # NAME TYPE [PROP=VALUE ...]
  local n=$1 t=$2; shift 2
  mkdir -p "$STATE/${n//\//%}/props"; echo "$t" > "$STATE/${n//\//%}/type"
  local kv; for kv in "$@"; do printf '%s' "${kv#*=}" > "$STATE/${n//\//%}/props/${kv%%=*}"; done
}
snaps() { local n=$1; shift; : > "$STATE/${n//\//%}/snaps"; local s; for s in "$@"; do printf '%s\t%s\n' "${s%=*}" "${s#*=}" >> "$STATE/${n//\//%}/snaps"; done; }
world() {
  export STATE=$root/state-$1
  rmtree "$STATE"; rmtree "$STATE.log"; rmtree "$STATE.pushes"; rmtree "$STATE.writes"
  mkdir -p "$STATE"; : > "$STATE.log"; : > "$STATE.pushes"
  # root 1: filesystems; the plan names the default tsformat
  mkds srcpool/tree/data filesystem org.znapzend:enabled=on org.znapzend:dst_mirror=dstpool/mirror/streams/zfs/host/tree/data 'org.znapzend:tsformat=%Y-%m-%d-%H%M%S'
  mkds dstpool/mirror/streams/zfs/host/tree/data filesystem
  mkds dstpool/mirror/streams/zfs/host/tree filesystem; mkds dstpool/mirror/streams/zfs/host filesystem; mkds dstpool/mirror/streams/zfs filesystem
  mkds dstpool/mirror/streams filesystem; mkds dstpool/mirror filesystem
  # alpha: a znapzend snapshot, then a NEWER hand-made one: the seed must be the znapzend one
  mkds srcpool/tree/data/alpha filesystem; snaps srcpool/tree/data/alpha "2001-11-10-030000=$((now - 4000))" "golden-marker=$((now - 10))"
  # beta: no snapshot at all (created after the last run): a seed snapshot is created
  mkds srcpool/tree/data/beta filesystem; snaps srcpool/tree/data/beta
  # existing: its destination exists; skipme: excluded
  mkds srcpool/tree/data/existing filesystem; snaps srcpool/tree/data/existing "2001-11-10-030000=$((now - 4000))"
  mkds dstpool/mirror/streams/zfs/host/tree/data/existing filesystem
  mkds srcpool/tree/data/skipme filesystem; snaps srcpool/tree/data/skipme "2001-11-10-030000=$((now - 4000))"
  # root 2: zvols (canmount does not apply to them)
  mkds srcpool/tree/vms filesystem org.znapzend:enabled=on org.znapzend:dst_mirror=dstpool/mirror/streams/zfs/host/tree/vms 'org.znapzend:tsformat=%Y-%m-%d-%H%M%S'
  mkds dstpool/mirror/streams/zfs/host/tree/vms filesystem
  # mac: ONLY hand-made snapshots (the golden ones of the Mac seat): znapzend would never find a base in the seed
  mkds srcpool/tree/vms/mac volume; snaps srcpool/tree/vms/mac "golden-v1=$((now - 9000))" "golden-v3=$((now - 20))"
  mkds srcpool/tree/vms/office volume; snaps srcpool/tree/vms/office "2001-11-11-030857=$((now - 3000))" "activated-keep=$((now - 5))"
  # root 3: a filesystem BEHIND the zvols in the order (the old script died on the first zvol and never reached it); its own tsformat
  mkds srcpool/tree/zdata filesystem org.znapzend:enabled=on org.znapzend:dst_mirror=dstpool/mirror/streams/zfs/host/tree/zdata 'org.znapzend:tsformat=%Y%m%dT%H%M%S'
  mkds dstpool/mirror/streams/zfs/host/tree/zdata filesystem
  mkds srcpool/tree/zdata/last filesystem; snaps srcpool/tree/zdata/last "20011110T030000=$((now - 4000))" "2001-11-11-030857=$((now - 100))"
}
run() { # env VAR=VALUE ... → the script's output in $root/out-<case>, its exit status in $root/rc-<case>
  local c=$1; shift
  echo "secret-token" > "$root/token"
  env PATH="$bin:$PATH" STATE="$STATE" ZB_TOKENFILE="$root/token" ZB_PUSHURL=https://gatus.invalid/push ZB_PUSHSUFFIX= ZB_GROUP=backups ZB_SRCPOOL=srcpool ZB_DSTKEY=mirror \
      ZB_EXCLUDES="srcpool/tree/data/skipme" "$@" bash "$script" > "$root/out-$c" 2>&1 && echo 0 > "$root/rc-$c" || echo $? > "$root/rc-$c"
}
dest() { [ -d "$STATE/${1//\//%}" ]; }

# ── case 1: the normal night with two new zvols ──────────────────────────────────────────────────────────────────────────────────────
world 1
run 1
[ "$(cat "$root/rc-1")" = 0 ] || { cat "$root/out-1" >&2; fail "case 1: the script must exit 0"; }
for ds in dstpool/mirror/streams/zfs/host/tree/data/alpha dstpool/mirror/streams/zfs/host/tree/data/beta dstpool/mirror/streams/zfs/host/tree/vms/mac dstpool/mirror/streams/zfs/host/tree/vms/office dstpool/mirror/streams/zfs/host/tree/zdata/last; do
  dest "$ds" || { cat "$root/out-1" >&2; fail "case 1: $ds was not seeded"; }
done
dest dstpool/mirror/streams/zfs/host/tree/data/skipme && fail "case 1: an excluded dataset was seeded"
# the zvol rule: no canmount call on a volume, and a filesystem BEHIND the zvols is still seeded and set
hasnt "$STATE.log" "set-on-volume"
has "$STATE.log" "set canmount=noauto dstpool/mirror/streams/zfs/host/tree/data/alpha"
has "$STATE.log" "set canmount=noauto dstpool/mirror/streams/zfs/host/tree/data/beta"
has "$STATE.log" "set canmount=noauto dstpool/mirror/streams/zfs/host/tree/zdata/last"
hasnt "$STATE.log" "canmount=noauto dstpool/mirror/streams/zfs/host/tree/vms"
[ "$(cat "$STATE/dstpool%mirror%streams%zfs%host%tree%vms%mac/type")" = volume ] || fail "case 1: the mac destination is not a volume"
# the seed base: the znapzend-named snapshot (alpha, office, zdata/last by ITS format), never a hand-made one
has "$STATE.log" "receive dstpool/mirror/streams/zfs/host/tree/data/alpha from srcpool/tree/data/alpha@2001-11-10-030000"
has "$STATE.log" "receive dstpool/mirror/streams/zfs/host/tree/vms/office from srcpool/tree/vms/office@2001-11-11-030857"
has "$STATE.log" "receive dstpool/mirror/streams/zfs/host/tree/zdata/last from srcpool/tree/zdata/last@20011110T030000"
hasnt "$STATE.log" "golden"
hasnt "$STATE.log" "activated-keep"
# no znapzend snapshot (beta, mac): one is created, named by the plan, and it is the base
grep -qE '^snapshot srcpool/tree/data/beta@[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$' "$STATE.log" || fail "case 1: no tsformat-named seed snapshot for beta"
grep -qE '^snapshot srcpool/tree/vms/mac@[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$' "$STATE.log" || fail "case 1: no tsformat-named seed snapshot for mac (only golden ones existed)"
grep -qE '^receive dstpool/mirror/streams/zfs/host/tree/vms/mac from srcpool/tree/vms/mac@[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$' "$STATE.log" || fail "case 1: mac was not seeded from the new seed snapshot"
# the existing destination and the plan roots are untouched
hasnt "$STATE.log" "receive dstpool/mirror/streams/zfs/host/tree/data/existing"
# the verdict: green, five seeds, one push to the group's row
[ "$(wc -l < "$STATE.pushes")" = 1 ] || fail "case 1: expected one push"
has "$STATE.pushes" "https://gatus.invalid/push/backups_znapzend-bootstrap?success=true&error="
has "$STATE.pushes" "5%20dataset(s)%20bootstrapped%20this%20run"
echo "ok 1: new zvols are seeded without canmount, the filesystem behind them too, seeds come from znapzend-named snapshots"

# ── case 2: running again finds nothing missing and writes nothing ───────────────────────────────────────────────────────────────────
: > "$STATE.log"; : > "$STATE.pushes"
run 2 STATE="$STATE"
[ "$(cat "$root/rc-2")" = 0 ] || fail "case 2: exit status"
[ ! -s "$STATE.log" ] || { cat "$STATE.log" >&2; fail "case 2: a second run wrote something"; }
has "$STATE.pushes" "success=true&error="
has "$STATE.pushes" "0%20dataset(s)%20bootstrapped%20this%20run"
echo "ok 2: the second run is a no-op with a green verdict"

# ── case 3: one dataset's failure never ends the run, and the verdict names the count ───────────────────────────────────────────────
world 3
run 3 STUB_FAIL_SET=dstpool/mirror/streams/zfs/host/tree/data/alpha STUB_FAIL_RECV=dstpool/mirror/streams/zfs/host/tree/data/beta
[ "$(cat "$root/rc-3")" = 0 ] || fail "case 3: the script must exit 0 even when seeds fail (the unit is Wants= of znapzend)"
dest dstpool/mirror/streams/zfs/host/tree/data/beta && fail "case 3: beta's failed receive left a destination"
for ds in dstpool/mirror/streams/zfs/host/tree/vms/mac dstpool/mirror/streams/zfs/host/tree/vms/office dstpool/mirror/streams/zfs/host/tree/zdata/last; do
  dest "$ds" || fail "case 3: $ds (behind the failures) was not seeded"
done
has "$root/out-3" "FAILED to seed dstpool/mirror/streams/zfs/host/tree/data/beta"
has "$root/out-3" "FAILED to set canmount=noauto on the seeded filesystem dstpool/mirror/streams/zfs/host/tree/data/alpha"
has "$STATE.pushes" "success=false&error=2%20bootstrap(s)%20failed,%203%20succeeded%20this%20run"
echo "ok 3: failures are counted and named, the run reaches every dataset, the verdict is red"

# ── case 4: a failing seed snapshot is a failure, not an abort ─────────────────────────────────────────────────────────────────────
world 4
run 4 STUB_FAIL_SNAPSHOT=1
[ "$(cat "$root/rc-4")" = 0 ] || fail "case 4: exit status"
has "$root/out-4" "FAILED to create seed snapshot srcpool/tree/data/beta@"
dest dstpool/mirror/streams/zfs/host/tree/data/alpha || fail "case 4: alpha (has a snapshot) must still be seeded"
has "$STATE.pushes" "success=false"
echo "ok 4: a source that cannot be snapshotted is reported and skipped"

# ── case 5: the budget defers instead of killing, and says so ──────────────────────────────────────────────────────────────────────
world 5
run 5 ZB_BUDGET=0
[ "$(cat "$root/rc-5")" = 0 ] || fail "case 5: exit status"
[ ! -s "$STATE.log" ] || fail "case 5: a seed ran past a budget of 0"
has "$STATE.pushes" "success=false&error=0%20seeded,%205%20deferred%20past%20the%200s%20budget"
echo "ok 5: past the budget the remaining seeds are deferred, named, and the verdict is red"

# ── case 6: an unreadable token cannot publish, and does not fail the run ───────────────────────────────────────────────────────────
world 6
run 6 ZB_TOKENFILE="$root/no-such-token"
[ "$(cat "$root/rc-6")" = 0 ] || fail "case 6: exit status"
has "$root/out-6" "cannot publish"
dest dstpool/mirror/streams/zfs/host/tree/vms/mac || fail "case 6: seeding must not depend on the token"
echo "ok 6: no token, no push, seeds still done"

# ── case 7: the declared destinations (ZB_MANIFEST) win over the stored properties ────────────────────────────────────────────────────
# The mirror of srcpool/tree/data was renamed to its rule-B path; the stored property still names the old path (znapzend's pre-start rewrites it
# after this unit). A plan declared since the last run (users/nixos) has no stored property yet; a stored plan is no longer declared; a declared
# plan has no destination (snapshots only).
export STATE=$root/state-7
rmtree "$STATE"; rmtree "$STATE.log"; rmtree "$STATE.pushes"
mkdir -p "$STATE"; : > "$STATE.log"; : > "$STATE.pushes"
for ds in dstpool/mirror dstpool/mirror/streams dstpool/mirror/streams/zfs dstpool/mirror/streams/zfs/host dstpool/mirror/streams/zfs/host/tree \
          dstpool/mirror/streams/zfs/host/tree/data dstpool/mirror/streams/zfs/host/tree/data/alpha dstpool/mirror/streams/zfs/host/users \
          dstpool/mirror/files dstpool/mirror/files/edge; do mkds "$ds" filesystem; done
mkds srcpool/tree/data filesystem org.znapzend:enabled=on org.znapzend:dst_mirror=dstpool/mirror/tree/ctr/data
mkds srcpool/tree/data/alpha filesystem; snaps srcpool/tree/data/alpha "2001-11-10-030000=$((now - 4000))"
mkds srcpool/users/nixos filesystem; snaps srcpool/users/nixos "2001-12-08-030000=$((now - 4000))"
mkds srcpool/retired filesystem org.znapzend:enabled=on org.znapzend:dst_mirror=dstpool/mirror/retired
printf 'dst_mirror=dstpool/mirror/streams/zfs/host/tree/data\nrecursive=on\nsrc=srcpool/tree/data\n' > "$root/zetup-data"
printf 'dst_mirror=dstpool/mirror/streams/zfs/host/users/nixos\nrecursive=on\nsrc=srcpool/users/nixos\n' > "$root/zetup-nixos"
printf 'enabled=on\nrecursive=on\nsrc=dstpool/mirror/files/edge\n' > "$root/zetup-local"
printf 'srcpool/tree/data\t%s\nsrcpool/users/nixos\t%s\ndstpool/mirror/files/edge\t%s\n' "$root/zetup-data" "$root/zetup-nixos" "$root/zetup-local" > "$root/manifest"
run 7 ZB_MANIFEST="$root/manifest"
[ "$(cat "$root/rc-7")" = 0 ] || { cat "$root/out-7" >&2; fail "case 7: exit status"; }
dest dstpool/mirror/tree/ctr/data && fail "case 7: the old path of a renamed mirror was seeded again"
dest dstpool/mirror/retired && fail "case 7: an undeclared stored plan was seeded"
hasnt "$STATE.log" "receive dstpool/mirror/tree"
hasnt "$STATE.log" "receive dstpool/mirror/streams/zfs/host/tree/data"
has "$STATE.log" "receive dstpool/mirror/streams/zfs/host/users/nixos from srcpool/users/nixos@2001-12-08-030000"
has "$root/out-7" "srcpool/tree/data moves from dstpool/mirror/tree/ctr/data to dstpool/mirror/streams/zfs/host/tree/data"
has "$root/out-7" "srcpool/retired carries a stored plan that is no longer declared"
has "$STATE.pushes" "1%20dataset(s)%20bootstrapped%20this%20run"
echo "ok 7: with the manifest, the declared destination wins: a renamed mirror is not seeded again, a new plan is seeded in its first run"

# ── case 8: a manifest that cannot be read stops the run before anything is written ──────────────────────────────────────────────────
: > "$STATE.log"; : > "$STATE.pushes"
run 8 ZB_MANIFEST="$root/no-such-manifest"
[ "$(cat "$root/rc-8")" = 1 ] || fail "case 8: an unreadable manifest must exit 1"
[ ! -s "$STATE.log" ] || fail "case 8: something was written without a readable manifest"
has "$root/out-8" "refusing to guess the destinations"
echo "ok 8: an unreadable manifest refuses instead of guessing"

# ── case 9: the pool and the destination key are settings, and an unset one fails closed ────────────────────────────────────────────
world 9
for var in ZB_SRCPOOL ZB_DSTKEY; do
  env -u "$var" PATH="$bin:$PATH" STATE="$STATE" ZB_TOKENFILE="$root/token" ZB_PUSHURL=https://gatus.invalid/push ZB_GROUP=backups \
      ZB_SRCPOOL=srcpool ZB_DSTKEY=mirror bash -c 'unset "$1"; exec bash "$2"' _ "$var" "$script" > "$root/out-9" 2>&1 && rc=0 || rc=$?
  [ "$rc" != 0 ] || fail "case 9: $var unset must fail"
  has "$root/out-9" "$var is not set"
  [ ! -s "$STATE.log" ] || fail "case 9: something was written with $var unset"
done
sync_script=$(dirname "$script")/znapzend-sync.sh
printf 'x\ty\n' > "$root/m9"
env -u ZNAPZEND_SYNC_POOLS PATH="$bin:$PATH" bash "$sync_script" "$root/m9" > "$root/out-9s" 2>&1 && rc=0 || rc=$?
[ "$rc" != 0 ] || fail "case 9: znapzend-sync.sh without ZNAPZEND_SYNC_POOLS must fail"
has "$root/out-9s" "ZNAPZEND_SYNC_POOLS is not set"
echo "ok 9: an unset pool or destination key fails closed"

echo "znapzend-bootstrap: all cases passed"
