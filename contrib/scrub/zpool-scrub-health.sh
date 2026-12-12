#!/usr/bin/env bash
# zpool-scrub-health POOL...: judge whether the scrub cycle of each pool is on track and clean, and push one verdict row.
#
# Green is not "a scrub finished recently" (a scrub policy that only advances in idle windows makes completion rare, so a
# completion stamp is red most of the time). Green is "on track AND clean", from three independent facts read live out of
# `zpool status -j`, with no stamps and no trust in a job's exit code:
#   1. clean, always and independent of scheduling: pool ONLINE, no data errors, no scan errors;
#   2. a pass in flight must be younger than PASS_MAX_DAYS (paused between windows is the normal state, not a fault);
#   3. a finished pass must have ended less than CYCLE_MAX_DAYS ago (passes still complete often enough).
# A running resilver is not a scrub: the cycle of that pool is not judged while it runs (fact 1 still is).
# The row is the AND of all pools. The script always exits 0: a verdict it cannot push is a warning on stderr.
#
# Environment:
#   TOKENFILE       file holding the bearer token of the status endpoint (whitespace is stripped)
#   PUSHURL         base address of the status endpoint's push API
#   PUSHSUFFIX      text appended to the row key (may be empty)
#   GROUP           group of the row; the row key is <GROUP>_zpool-scrub<PUSHSUFFIX>
#   PASS_MAX_DAYS   an in-flight pass older than this is stalled, not slow
#   CYCLE_MAX_DAYS  a completed pass older than this means cycling has stopped
# Commands used from PATH: zpool, jq, curl, date, tr, sed.
set -uo pipefail

: "${TOKENFILE:?TOKENFILE is not set}" "${PUSHURL:?PUSHURL is not set}" "${GROUP:?GROUP is not set}"
: "${PASS_MAX_DAYS:?PASS_MAX_DAYS is not set}" "${CYCLE_MAX_DAYS:?CYCLE_MAX_DAYS is not set}"
PUSHSUFFIX=${PUSHSUFFIX-}
NOW=$(date +%s)
PASS_MAX=$(( PASS_MAX_DAYS * 86400 ))
CYCLE_MAX=$(( CYCLE_MAX_DAYS * 86400 ))

problems=""
note() { problems="${problems}${problems:+; }$1"; }

for pool in "$@"; do
  j=$(zpool status -j --json-int "$pool" 2>/dev/null) || { note "$pool: zpool status failed"; continue; }
  q() { printf '%s' "$j" | jq -r ".pools.\"$pool\".$1 // empty" 2>/dev/null; }

  pstate=$(q 'state'); errc=$(q 'error_count')
  sstate=$(q 'scan_stats.state'); sfunc=$(q 'scan_stats.function')
  startt=$(q 'scan_stats.start_time'); endt=$(q 'scan_stats.end_time')
  serr=$(q 'scan_stats.errors'); issued=$(q 'scan_stats.issued'); toex=$(q 'scan_stats.to_examine')

  # 1. Clean: independent of any scrub schedule, so a checksum error surfaces at the next run.
  [ "$pstate" = "ONLINE" ] || note "$pool: pool $pstate"
  [ "${errc:-0}" = "0" ] || note "$pool: $errc data error(s)"
  [ "${serr:-0}" = "0" ] || note "$pool: $serr scan error(s)"

  # A resilver is not a scrub; do not judge the scrub cycle while one runs.
  if [ "$sfunc" = "RESILVER" ] && [ "$sstate" = "SCANNING" ]; then continue; fi

  if [ "$sstate" = "SCANNING" ]; then
    # 2. In flight: green while the pass is younger than the deadline.
    age=$(( NOW - ${startt:-0} ))
    if [ "${startt:-0}" -gt 0 ] && [ "$age" -gt "$PASS_MAX" ]; then
      pct=0; [ "${toex:-0}" -gt 0 ] && pct=$(( 100 * ${issued:-0} / toex ))
      note "$pool: pass stalled $(( age / 86400 ))d at ${pct}% (windows not firing?)"
    fi
  elif [ "${endt:-0}" -gt 0 ]; then
    # 3. Completed: passes must still complete often enough.
    age=$(( NOW - endt ))
    [ "$age" -gt "$CYCLE_MAX" ] && note "$pool: last completed scrub $(( age / 86400 ))d ago"
  else
    note "$pool: never scrubbed"
  fi
done

if [ -z "$problems" ]; then ok=true; else ok=false; fi

if [ ! -r "$TOKENFILE" ]; then
  echo "zpool-scrub-health: token $TOKENFILE not readable — cannot publish" >&2
  exit 0
fi
token=$(tr -d '[:space:]' < "$TOKENFILE")
# -g/--globoff: arbitrary error text can contain [ ] and break curl's URL globbing before any request is sent.
urlerr=$(printf '%s' "$problems" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/&/%26/g' -e 's/#/%23/g' -e 's/+/%2B/g')
if curl -sf -g -m 15 -o /dev/null -X POST -H "Authorization: Bearer $token" \
     "$PUSHURL/${GROUP}_zpool-scrub$PUSHSUFFIX?success=$ok&error=$urlerr"; then
  echo "zpool-scrub-health: pushed success=$ok ${problems:+($problems)}"
else
  echo "zpool-scrub-health: WARN push failed (gatus unreachable?)" >&2
fi
exit 0
