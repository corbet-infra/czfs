#!/usr/bin/env bash
# znapzend-sync.sh MANIFEST — bring the org.znapzend:* plan properties of this host to their declaration, touching only what differs.
#
# MANIFEST: one "<dataset><TAB><zetup file>" line per declared plan. A zetup file is znapzend's own key=value export of a plan (what
# `znapzendzetup export` prints), written by the deployment module from its Nix declaration, with the plan units in
# znapzend's canonical spelling (1week -> 1weeks), so the stored values compare byte for byte. Needs zfs and znapzendzetup on PATH.
# ZNAPZEND_SYNC_POOLS (required, space-separated) names the pools whose stored plans are read; unset or empty is an error.
# ZNAPZEND_SYNC_DRYRUN=1 reads and compares, prints what it would write, and writes nothing.
#
# WHY NOT `znapzendzetup import --write`: znapzend stores a plan by deleting every org.znapzend:* property of the
# dataset and then running one `zfs set` per property (ZnapZend::Config::setBackupSet). A kill between those steps (a start timeout, a
# switch, a power cut) leaves a dataset with half a plan or none, and the next run silently skips it: once an aborted
# delete-everything-then-import-everything start left 19 of 29 plans missing. This script is built so that no abort can do that:
#   1. both reads come first and change nothing; a failed read ends the script with every plan as it was;
#   2. a plan is written with ONE `zfs set` carrying every key that differs: one transaction group, so the plan on disk is the old one or
#      the new one, never a mix; a new plan appears whole (src_plan, the key that makes a dataset a plan, arrives together with the rest);
#   3. keys of a plan that the declaration no longer names are inherited AFTER the set: an abort in between leaves a whole plan carrying
#      one stale key, which the next start removes;
#   4. nothing is deleted and re-imported; only a stored plan on a dataset the declaration does not name at all is removed (znapzend's
#      own `delete`, the `pure` semantics), and an empty manifest is refused rather than read as "remove every plan";
#   5. plans are independent: one that cannot be written is reported and the others are still done.
# Idle on the server: two reads (about 20 s), no write when the declaration is current.
set -euo pipefail

manifest=${1:?usage: znapzend-sync.sh MANIFEST}
dry=${ZNAPZEND_SYNC_DRYRUN:-0}
prefix=org.znapzend
read -r -a pools <<< "${ZNAPZEND_SYNC_POOLS-}"
if [ "${#pools[@]}" -eq 0 ]; then echo "znapzend-sync: ZNAPZEND_SYNC_POOLS is not set" >&2; exit 2; fi

log() { echo "znapzend pre-start: $*"; }
# Priority 3 (err) in the journal through the syslog level prefix; the wording avoids the patterns of the znapzend-journal row.
err() { echo "<3>znapzend pre-start: $*" >&2; }

declare -A zfile=()
while IFS=$'\t' read -r ds file; do
  [ -n "$ds" ] || continue
  zfile[$ds]=$file
done < "$manifest"
if [ "${#zfile[@]}" -eq 0 ]; then
  err "the manifest $manifest declares no plan; refusing to read that as 'remove every plan'"
  exit 1
fi

work=$(mktemp -d)
trap 'rm -f -- "$work/plans" "$work/live" "$work/live.err"; rmdir -- "$work"' EXIT

# Read 1: every dataset that stores a plan. src_plan is the key a plan cannot do without; -s local leaves inherited and received values out.
log "reading the stored plans"
zfs get -H -s local -r -t filesystem,volume -o name "$prefix:src_plan" "${pools[@]}" > "$work/plans"
declare -A stored=()
while IFS= read -r ds; do
  [ -n "$ds" ] && stored[$ds]=1
done < "$work/plans"

# Read 2: every local org.znapzend:* property of the declared datasets, in one call.
if ! zfs get -H -s local -o name,property,value all "${!zfile[@]}" > "$work/live" 2> "$work/live.err"; then
  if [ ! -s "$work/live" ]; then
    err "cannot read the properties of the declared datasets: $(head -c 400 "$work/live.err")"
    exit 1
  fi
  err "some declared datasets could not be read: $(head -c 400 "$work/live.err")"
fi
declare -A live=()
declare -A livekeys=()
while IFS=$'\t' read -r ds prop value; do
  case $prop in
    "$prefix":*)
      key=${prop#"$prefix":}
      live["$ds|$key"]=$value
      livekeys[$ds]="${livekeys[$ds]:-} $key"
      ;;
  esac
done < "$work/live"

failed=0
changed=0
for ds in "${!zfile[@]}"; do
  file=${zfile[$ds]}

  # The keys znapzendzetup import writes: the file's own (but `src`, which is the dataset itself) and the buffer keys it derives from
  # mbuffer and mbuffer_size for the source and for every destination.
  declare -A want=()
  declare -A cfg=()
  ok=1
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    key=${line%%=*}
    value=${line#*=}
    case $key in
      src) continue ;;
      enabled | mbuffer | mbuffer_size | post_znap_cmd | pre_znap_cmd | recursive | src_plan | tsformat | zend_delay) ;;
      dst_[A-Za-z0-9]* | dst_[A-Za-z0-9]*_plan) ;;
      *)
        err "$ds: $file names a key this script does not know ($key); the plan is left as it is"
        ok=0
        ;;
    esac
    cfg[$key]=$value
    want[$key]=$value
  done < "$file"
  if [ "$ok" = 1 ] && [ -z "${cfg[src_plan]:-}" ]; then
    err "$ds: $file has no src_plan; the plan is left as it is"
    ok=0
  fi
  if [ "$ok" = 0 ]; then
    failed=$((failed + 1))
    unset want cfg
    continue
  fi
  want[src_mbuffer]=${cfg[mbuffer]:-off}
  want[src_mbuffer_size]=${cfg[mbuffer_size]:-1G}
  for key in "${!cfg[@]}"; do
    case $key in
      dst_*_plan) ;;
      dst_*)
        want[${key}_mbuffer]=${cfg[mbuffer]:-off}
        want[${key}_mbuffer_size]=${cfg[mbuffer_size]:-1G}
        ;;
    esac
  done

  set_args=()
  for key in "${!want[@]}"; do
    have=${live["$ds|$key"]-}
    if [ "$have" != "${want[$key]}" ]; then
      log "$ds: $prefix:$key is ${have:-<unset>}, declared ${want[$key]}"
      set_args+=("$prefix:$key=${want[$key]}")
    fi
  done
  stale_keys=()
  for key in ${livekeys[$ds]:-}; do
    if [ -z "${want[$key]+x}" ]; then
      log "$ds: $prefix:$key is stored but not declared"
      stale_keys+=("$key")
    fi
  done
  unset want cfg

  [ "${#set_args[@]}" -gt 0 ] || [ "${#stale_keys[@]}" -gt 0 ] || continue
  changed=$((changed + 1))
  [ "$dry" = 1 ] && continue

  if [ "${#set_args[@]}" -gt 0 ]; then
    if ! zfs set "${set_args[@]}" "$ds"; then
      err "$ds: the plan could not be written; it stays as it was"
      failed=$((failed + 1))
      continue
    fi
  fi
  for key in "${stale_keys[@]}"; do
    zfs inherit "$prefix:$key" "$ds" || { err "$ds: $prefix:$key could not be removed"; failed=$((failed + 1)); }
  done
done

# pure: a plan stored on a dataset the declaration does not name is removed (znapzend's own delete).
for ds in "${!stored[@]}"; do
  [ -z "${zfile[$ds]:-}" ] || continue
  log "$ds: a stored plan that is not declared"
  changed=$((changed + 1))
  [ "$dry" = 1 ] && continue
  znapzendzetup delete "$ds" || { err "$ds: the undeclared plan could not be removed"; failed=$((failed + 1)); }
done

if [ "$changed" -eq 0 ] && [ "$failed" -eq 0 ]; then
  log "${#zfile[@]} declared plans are current; nothing to write"
else
  log "$changed of ${#zfile[@]} plans $([ "$dry" = 1 ] && echo 'would change (dry run)' || echo 'changed'), $failed failed"
fi
[ "$failed" -eq 0 ]
