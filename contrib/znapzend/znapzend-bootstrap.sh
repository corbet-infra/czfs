#!/usr/bin/env bash
# znapzend-bootstrap.sh — seed every znapzend destination dataset that does not exist yet, then publish one gatus verdict.
# Run by systemd.services.znapzend-bootstrap (znapzend-bootstrap.nix, which explains WHY the unit exists); the behaviour is tested by
# znapzend-bootstrap.test.sh against a stub `zfs`.
#
# Configuration, all from the environment (the unit exports them):
#   ZB_TOKENFILE   file holding the bearer token of the gatus push endpoint
#   ZB_PUSHURL     push endpoint base, ZB_PUSHSUFFIX its suffix, ZB_GROUP the gatus group (the row is `<group>_znapzend-bootstrap`)
#   ZB_EXCLUDES    space-separated dataset patterns that are never seeded (the znapzend-zfs monitor target's excludePatterns)
#   ZB_BUDGET      seconds the seeding may run, checked BETWEEN seeds (default 4 h)
#   ZB_SRCPOOL     the pool whose plans are seeded (required; no default: a script that guessed a pool would touch the wrong one)
#   ZB_DSTKEY      the destination key of the plans, the part after dst_ in the property org.znapzend:dst_<key> (required)
#   ZB_MANIFEST    znapzend's plan manifest (one "<dataset><TAB><zetup file>" line per DECLARED plan, the file znapzend-sync.sh applies); optional
# On PATH: zfs, curl, awk, sed, grep, sort, cut, tr, date.
#
# Three rules this script is built on (each one was a real failure):
#
#   1. One dataset never ends the run. The unit runs under `Wants=` from znapzend.service, but a script that DIED on the first problem
#      never reached the datasets behind it and never pushed its verdict: on two nights in a row the 03:00 run seeded a new zvol and
#      then died on `zfs set canmount=noauto` ("'canmount' does not apply to datasets of this type": a volume has no canmount), so every
#      destination behind it stayed missing and the gatus row went silent for 26 h. No `-e` here, every step that can
#      fail is checked, and a failure is counted, named and published.
#   2. A property is set only where it applies. A new destination FILESYSTEM gets canmount=noauto (the fleet convention for znapzend
#      destinations, see the earlier reconciliation: a receive tree with many small datasets never auto-mounts); a new destination
#      VOLUME gets nothing, canmount does not exist for it. No other property is ever touched.
#   3. The seed is a snapshot znapzend itself recognises. znapzend finds the common base of its next incremental send among the snapshots
#      whose names match the plan's tsformat and ignores every other name. A seed sent from a hand-made snapshot (golden-v3, a test
#      marker) leaves the destination without a common base: the next run fails on it ("destination exists") for ever. So the base is the
#      newest snapshot whose name matches the root's tsformat; a source without one gets a new snapshot named by the tsformat first.
#   4. The destination is the DECLARED one. This unit runs BEFORE znapzend's pre-start, and that pre-start is what writes a changed plan into
#      the source's org.znapzend:* properties. Reading the destination off the properties alone, the first run after a switch that moved a
#      mirror (a rename of the backup tree) would find the OLD path missing and seed a full copy there,
#      next to the renamed mirror. With ZB_MANIFEST the destination of every declared plan comes from its zetup file (dst_<ZB_DSTKEY>=); a
#      stored plan that is no longer declared (the pre-start removes it) and a declared plan without a destination (snapshots only) are skipped.
#      Without ZB_MANIFEST the stored property is used, as before.
set -uo pipefail

TOKENFILE=${ZB_TOKENFILE:?ZB_TOKENFILE is not set}
PUSHURL=${ZB_PUSHURL:?ZB_PUSHURL is not set}
PUSHSUFFIX=${ZB_PUSHSUFFIX-}
GROUP=${ZB_GROUP:?ZB_GROUP is not set}
SRCPOOL=${ZB_SRCPOOL:?ZB_SRCPOOL is not set}
DSTKEY=${ZB_DSTKEY:?ZB_DSTKEY is not set}
DSTPROP=org.znapzend:dst_$DSTKEY
BUDGET=${ZB_BUDGET:-$(( 4 * 3600 ))}
read -r -a EXCLUDES <<< "${ZB_EXCLUDES-}"
MANIFEST=${ZB_MANIFEST-}

# The declared destination of every plan in the manifest ("" for a plan without one). DECLARED[root] is set for every declared plan.
declare -A DECLARED=()
if [ -n "$MANIFEST" ]; then
  if [ ! -r "$MANIFEST" ]; then
    echo "znapzend-bootstrap: the plan manifest $MANIFEST is not readable; refusing to guess the destinations" >&2
    exit 1
  fi
  while IFS=$'\t' read -r mds mfile; do
    [ -n "$mds" ] || continue
    DECLARED[$mds]=$(sed -n "s/^dst_${DSTKEY}=//p" "$mfile" | head -n 1)
  done < "$MANIFEST"
fi

is_excluded() {
  local ds="$1" pat
  for pat in "${EXCLUDES[@]:-}"; do
    [ -z "$pat" ] && continue
    case "$ds" in "$pat"|"$pat"/*) return 0;; esac
  done
  return 1
}

push() {
  local name="$1" ok="$2" err="$3" key token urlerr
  if [ ! -r "$TOKENFILE" ]; then
    echo "znapzend-bootstrap: token $TOKENFILE not readable — cannot publish" >&2
    return 0
  fi
  token=$(tr -d '[:space:]' < "$TOKENFILE")
  key="${GROUP}_${name}"
  urlerr=$(printf '%s' "$err" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/&/%26/g' -e 's/#/%23/g' -e 's/+/%2B/g')
  # -g/--globoff: see nixbackup.monitor's push() — arbitrary error text can contain [ ]
  # and break curl's default URL-globbing before any request is even sent.
  if curl -sf -g -m 15 -o /dev/null -X POST -H "Authorization: Bearer $token" \
       "$PUSHURL/$key$PUSHSUFFIX?success=$ok&error=$urlerr"; then
    echo "znapzend-bootstrap: pushed $name success=$ok ${err:+($err)}"
  else
    echo "znapzend-bootstrap: WARN push failed for $name (gatus unreachable?)" >&2
  fi
}

# The regular expression (ERE) of the snapshot names a strftime format produces: the specifiers znapzend plans use, everything else literal.
tsformat_regex() {
  printf '%s' "$1" | sed -e 's/[][\.^$*+?(){}|\\]/\\&/g' -e 's/%Y/[0-9]{4}/g' -e 's/%[mdHMSy]/[0-9]{2}/g'
}

# newest_plan_snapshot DATASET TSFORMAT: the newest snapshot of DATASET (full name) whose name after the @ is a znapzend name; empty if none.
newest_plan_snapshot() {
  local ds="$1" re name creation best="" best_t=-1
  re=$(tsformat_regex "$2")
  while IFS=$'\t' read -r name creation; do
    [ -n "$name" ] || continue
    [[ "${name#*@}" =~ ^${re}$ ]] || continue
    if [ "$creation" -ge "$best_t" ]; then best=$name; best_t=$creation; fi
  done < <(zfs list -t snapshot -H -o name,creation -p -d 1 "$ds" 2>/dev/null)
  printf '%s' "$best"
}

mapfile -t ROOTS < <(zfs get -s local -Ho name,value org.znapzend:enabled -r "$SRCPOOL" 2>/dev/null | awk '$2=="on"{print $1}')
# With the manifest, a plan declared since the last run is seeded in this run too (its properties are written only by the pre-start that follows).
if [ -n "$MANIFEST" ]; then
  for mds in "${!DECLARED[@]}"; do
    [ -n "${DECLARED[$mds]}" ] || continue
    printf '%s\n' "${ROOTS[@]:-}" | grep -qxF -- "$mds" || ROOTS+=("$mds")
  done
fi

# Collect every missing (src, dst, tsformat) triple across all plans first, THEN sort shallowest destination first, so a parent dataset
# lands before a child that depends on it existing.
missing=()
for root in "${ROOTS[@]:-}"; do
  [ -z "$root" ] && continue
  is_excluded "$root" && continue
  if [ -n "$MANIFEST" ]; then
    if [ -z "${DECLARED[$root]+x}" ]; then
      echo "znapzend-bootstrap: $root carries a stored plan that is no longer declared (znapzend's pre-start removes it) — skipped"
      continue
    fi
    dst=${DECLARED[$root]}
    [ -n "$dst" ] || continue   # a declared plan without a destination: snapshots only, nothing to seed
    stored=$(zfs get -Ho value "$DSTPROP" "$root" 2>/dev/null)
    if [ -n "$stored" ] && [ "$stored" != "-" ] && [ "$stored" != "$dst" ]; then
      echo "znapzend-bootstrap: $root moves from $stored to $dst (znapzend's pre-start writes the new destination); seeding against $dst"
    fi
  else
    dst=$(zfs get -Ho value "$DSTPROP" "$root" 2>/dev/null)
    if [ -z "$dst" ] || [ "$dst" = "-" ]; then
      echo "znapzend-bootstrap: WARN $root has no $DSTPROP property — skipped" >&2
      continue
    fi
  fi
  tsformat=$(zfs get -Ho value org.znapzend:tsformat "$root" 2>/dev/null)
  if [ -z "$tsformat" ] || [ "$tsformat" = "-" ]; then tsformat='%Y-%m-%d-%H%M%S'; fi # znapzend's own default
  while IFS= read -r src_ds; do
    [ -z "$src_ds" ] && continue
    is_excluded "$src_ds" && continue
    rel="${src_ds#"$root"}"
    dst_ds="$dst$rel"
    zfs list -H -o name "$dst_ds" >/dev/null 2>&1 && continue
    missing+=("$src_ds"$'\t'"$dst_ds"$'\t'"$tsformat")
    # NO `tail -n +2` HERE. `zfs list -r` emits the ROOT first and then its children, so
    # dropping line 1 drops the plan root itself and leaves only descendants. That defeats
    # the shallowest-first ordering below, whose entire purpose is that a parent lands
    # before a child that needs it to exist: `zfs receive` without `-p` refuses to create a
    # missing parent, so the child fails, and it fails identically on every subsequent run.
    #
    # Not hypothetical. `<pool>/<tree>/msg` was declared in the storage declaration but its destination
    # was never materialized; this robot tried to seed the CHILD `.../msg/<child>` into a
    # parent that did not exist and failed nightly with "cannot open
    # '<dest>/<tree>/msg': dataset does not exist", holding three gatus rows red
    # for days. The repair unit could not repair the one case it was written for.
    #
    # The root is safe to include: `rel` is empty for it, so `dst_ds` is exactly `$dst`.
  done < <(zfs list -H -o name -r "$root" 2>/dev/null)
done

if [ "${#missing[@]}" -gt 0 ]; then
  mapfile -t missing < <(printf '%s\n' "${missing[@]}" \
    | awk -F'\t' '{ n = split($2, p, "/"); print n "\t" $0 }' | sort -n -t$'\t' -k1,1 | cut -f2-)
fi

bootstrapped=0
failed=0
deferred=0
# WALL-CLOCK BUDGET, checked BETWEEN seeds and never during one. Two separate hazards, both
# observed once: a 1.85T dataset (a model store) entered the queue, every run
# spent its whole timeout on that one seed and was then SIGKILLed by TimeoutStartSec — so
# (a) nothing behind it in the queue was ever reached, for weeks, and the row still said
# "0 failed" because the process never got to push at all, and (b) the kill landed in the
# middle of a `zfs receive`, which is how a partial/resumable receive gets stranded on the
# destination (this doc's own incident had exactly that cleanup).
#
# Ordering stays SHALLOWEST-FIRST — that is a correctness constraint (`zfs receive` without
# -p cannot create missing parents), not a performance choice, so it cannot be reordered to
# put small datasets first. The budget is what makes head-of-line blocking survivable
# instead: whatever does not fit is deferred, named, and retried tomorrow, and the run still
# ends cleanly with a truthful verdict rather than being killed silently.
started=$(date +%s)
for triple in "${missing[@]:-}"; do
  [ -z "$triple" ] && continue
  if [ $(( $(date +%s) - started )) -ge "$BUDGET" ]; then
    deferred=$((deferred+1))
    continue
  fi
  IFS=$'\t' read -r src_ds dst_ds tsformat <<< "$triple"
  snap=$(newest_plan_snapshot "$src_ds" "$tsformat")
  if [ -z "$snap" ]; then
    # A source child can legitimately appear after the latest 03:00 run, or carry only hand-made snapshots (rule 3 above). Waiting
    # for the next run leaves the destination structurally absent, and this repair unit then has nothing it can send. Create only the
    # missing first snapshot, named by the plan's tsformat, so it becomes the ordinary common incremental base that znapzend will
    # retain and prune itself from the next scheduled run onward.
    snap="$src_ds@$(date +"$tsformat")"
    echo "znapzend-bootstrap: $src_ds has no snapshot named by the plan ($tsformat); creating seed $snap"
    if ! zfs snapshot "$snap"; then
      echo "znapzend-bootstrap: FAILED to create seed snapshot $snap" >&2
      failed=$((failed+1))
      continue
    fi
  fi
  echo "znapzend-bootstrap: BOOTSTRAPPING $dst_ds from $snap"
  if ! zfs send "$snap" | zfs receive -u "$dst_ds"; then
    echo "znapzend-bootstrap: FAILED to seed $dst_ds from $snap" >&2
    failed=$((failed+1))
    continue
  fi
  # Rule 2: what to set depends on what the receive created.
  type=$(zfs get -Ho value type "$dst_ds" 2>/dev/null)
  case "$type" in
    filesystem)
      if zfs set canmount=noauto "$dst_ds"; then
        echo "znapzend-bootstrap: OK $dst_ds seeded from $snap, canmount=noauto set"
        bootstrapped=$((bootstrapped+1))
      else
        echo "znapzend-bootstrap: FAILED to set canmount=noauto on the seeded filesystem $dst_ds" >&2
        failed=$((failed+1))
      fi
      ;;
    volume)
      echo "znapzend-bootstrap: OK $dst_ds (volume) seeded from $snap; canmount does not apply to a volume, nothing to set"
      bootstrapped=$((bootstrapped+1))
      ;;
    *)
      echo "znapzend-bootstrap: FAILED to read the type of the seeded dataset $dst_ds (got '${type:-nothing}'); its properties are not set" >&2
      failed=$((failed+1))
      ;;
  esac
done

if [ "$failed" -gt 0 ]; then
  push "znapzend-bootstrap" false "$failed bootstrap(s) failed, $bootstrapped succeeded this run — see journalctl -u znapzend-bootstrap"
elif [ "$deferred" -gt 0 ]; then
  # Deferring is not a failure, but it must never be SILENT: a queue that cannot drain
  # inside the budget will not drain tomorrow either, and that is the state that hid the
  # exchange/clouds leaves for weeks behind one oversized dataset.
  push "znapzend-bootstrap" false "$bootstrapped seeded, $deferred deferred past the ${BUDGET}s budget — queue is not draining, see journalctl -u znapzend-bootstrap"
else
  push "znapzend-bootstrap" true "$bootstrapped dataset(s) bootstrapped this run"
fi

exit 0
