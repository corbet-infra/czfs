#!/usr/bin/env bash
# The behaviour of zpool-scrub-health.sh against a stub `zpool`, a stub `curl` and a stub `date` (jq, tr and sed are the real
# ones). Each case gives pool states as `zpool status -j` JSON and checks the pushed verdict, the messages and the exit code.
#   usage: zpool-scrub-health.test.sh [SCRIPT]       (default: the script next to this file)
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=${1:-$here/zpool-scrub-health.sh}
root=$(mktemp -d)
rmtree() { [ ! -e "$1" ] || find "$1" -delete; }
trap 'rmtree "$root"' EXIT
bin=$root/bin
mkdir -p "$bin"

fail() { echo "FAIL: $*" >&2; exit 1; }
# `-F --`: the text is searched literally and can start with a dash
has() { grep -qF -- "$2" "$1" || { echo "--- $1:" >&2; cat "$1" >&2; fail "expected in $1: $2"; }; }
hasnt() { if grep -qF -- "$2" "$1"; then echo "--- $1:" >&2; cat "$1" >&2; fail "unexpected in $1: $2"; fi; }

# the build sandbox has no /usr/bin/env
printf '#!%s\n' "$BASH" > "$bin/zpool"
cat >> "$bin/zpool" <<'STUB'
# zpool status -j --json-int POOL: the pool's JSON from $FIX/POOL.json, else fail as for an unknown pool
[ "$1 $2 $3" = "status -j --json-int" ] || { echo "stub zpool: unexpected: $*" >&2; exit 2; }
[ -r "$FIX/$4.json" ] || { echo "cannot open '$4': no such pool" >&2; exit 1; }
cat "$FIX/$4.json"
STUB
printf '#!%s\n' "$BASH" > "$bin/curl"
cat >> "$bin/curl" <<'STUB'
printf '%s\n' "$*" >> "$CURL_LOG"
exit "${CURL_RC:-0}"
STUB
printf '#!%s\n' "$BASH" > "$bin/date"
cat >> "$bin/date" <<'STUB'
[ "$*" = "+%s" ] || { echo "stub date: unexpected: $*" >&2; exit 2; }
echo "$NOW_FIXED"
STUB
chmod +x "$bin/zpool" "$bin/curl" "$bin/date"
for t in jq tr sed; do command -v "$t" >/dev/null || fail "$t is not on PATH"; done

day=86400
now=2000000000
export NOW_FIXED=$now
# pool NAME STATE ERRORS SCAN_STATE FUNCTION START END SCAN_ERRORS ISSUED TO_EXAMINE  ("" leaves a field out)
pool() {
  jq -n --arg n "$1" --arg st "$2" --arg ec "$3" --arg ss "$4" --arg fn "$5" --arg s "$6" --arg e "$7" --arg se "$8" \
        --arg is "$9" --arg te "${10}" '
    def num($v): if $v == "" then empty else ($v | tonumber) end;
    {pools: {($n): ({state: $st, error_count: num($ec)}
      + {scan_stats: ({state: $ss, function: $fn} + ({start_time: num($s)} // {}) + ({end_time: num($e)} // {})
      + ({errors: num($se)} // {}) + ({issued: num($is)} // {}) + ({to_examine: num($te)} // {}))})}}' > "$FIX/$1.json"
}

n=0
# run CASE POOL...: a fresh directory, the script with the stubs first on PATH; leaves $out, $err, $log, $rc
run() {
  n=$((n + 1)); c=$root/case$n
  mkdir -p "$c"; out=$c/out; err=$c/err; log=$c/curl
  : > "$log"
  set +e
  env PATH="$bin:$PATH" FIX="$FIX" CURL_LOG="$log" CURL_RC="${CURL_RC:-0}" \
      TOKENFILE="${TOKENFILE:-$tokenfile}" PUSHURL=https://status.example/api/v1/endpoints GROUP=backups PUSHSUFFIX=_host \
      PASS_MAX_DAYS=35 CYCLE_MAX_DAYS=60 bash "$script" "$@" > "$out" 2> "$err"
  rc=$?
  set -e
  [ "$rc" = 0 ] || fail "case $n: exit $rc"
}
newcase() { FIX=$root/fix$((n + 1)); mkdir -p "$FIX"; }
tokenfile=$root/token
printf '  s3cret\n' > "$tokenfile"
url=https://status.example/api/v1/endpoints/backups_zpool-scrub_host

# 1. clean, last pass ended 10 days ago: green; the token is stripped of whitespace; the row key carries group and suffix
newcase; pool tank ONLINE 0 FINISHED SCRUB $((now - 12 * day)) $((now - 10 * day)) 0 100 100
run tank
has "$log" "-sf -g -m 15 -o /dev/null -X POST -H Authorization: Bearer s3cret $url?success=true&error="
has "$out" "zpool-scrub-health: pushed success=true "
[ "$(wc -l < "$log")" = 1 ] || fail "case $n: one push expected"

# 2. degraded pool with data and scan errors: all three facts named, the text URL-encoded
newcase; pool tank DEGRADED 3 FINISHED SCRUB $((now - 2 * day)) $((now - day)) 2 100 100
run tank
has "$log" "?success=false&error=tank:%20pool%20DEGRADED;%20tank:%203%20data%20error(s);%20tank:%202%20scan%20error(s)"
has "$out" "pushed success=false (tank: pool DEGRADED; tank: 3 data error(s); tank: 2 scan error(s))"

# 3. a pass in flight for 40 days (deadline 35): stalled, with its progress
newcase; pool tank ONLINE 0 SCANNING SCRUB $((now - 40 * day)) "" 0 35 100
run tank
has "$out" "tank: pass stalled 40d at 35% (windows not firing?)"

# 4. a pass in flight for 20 days and paused: the normal state, green
newcase; pool tank ONLINE 0 SCANNING SCRUB $((now - 20 * day)) "" 0 10 100
run tank
has "$log" "?success=true&error="
# 5. a stalled pass with nothing to examine reports 0 %
newcase; pool tank ONLINE 0 SCANNING SCRUB $((now - 36 * day)) "" 0 5 0
run tank
has "$out" "tank: pass stalled 36d at 0%"

# 6. a running resilver: the cycle is not judged (an old start does not count), cleanliness still is
newcase; pool tank ONLINE 0 SCANNING RESILVER $((now - 90 * day)) "" 0 1 100
run tank
has "$log" "success=true"
newcase; pool tank DEGRADED 0 SCANNING RESILVER $((now - 90 * day)) "" 0 1 100
run tank
has "$out" "(tank: pool DEGRADED)"

# 7. the last pass ended 61 days ago (deadline 60): cycling stopped
newcase; pool tank ONLINE 0 FINISHED SCRUB $((now - 63 * day)) $((now - 61 * day)) 0 100 100
run tank
has "$out" "tank: last completed scrub 61d ago"

# 8. no pass ever: never scrubbed
newcase; pool tank ONLINE 0 NONE NONE "" "" "" "" ""
run tank
has "$out" "tank: never scrubbed"

# 9. two pools and an unknown one: one row, the AND of all, problems joined in order
newcase; pool tank ONLINE 0 FINISHED SCRUB $((now - 2 * day)) $((now - day)) 0 100 100
pool cold ONLINE 1 FINISHED SCRUB $((now - 2 * day)) $((now - day)) 0 100 100
run tank cold gone
has "$out" "pushed success=false (cold: 1 data error(s); gone: zpool status failed)"
[ "$(wc -l < "$log")" = 1 ] || fail "case $n: one push expected"

# 10. URL-sensitive characters in the text are escaped (% first, then space & # +)
newcase; pool 'a%b&c#d+e' ONLINE 0 NONE NONE "" "" "" "" ""
run 'a%b&c#d+e'
has "$log" "error=a%25b%26c%23d%2Be:%20never%20scrubbed"

# 11. the token is not readable: no push, a message, still exit 0
newcase; pool tank ONLINE 0 NONE NONE "" "" "" "" ""
TOKENFILE=$root/missing run tank
has "$err" "zpool-scrub-health: token $root/missing not readable — cannot publish"
[ ! -s "$log" ] || fail "case $n: no push expected"

# 12. the push fails: a warning, still exit 0
newcase; pool tank ONLINE 0 FINISHED SCRUB $((now - 2 * day)) $((now - day)) 0 100 100
CURL_RC=22 run tank
has "$err" "zpool-scrub-health: WARN push failed (gatus unreachable?)"
hasnt "$out" "pushed"

echo "zpool-scrub-health.test.sh: $n cases passed"
