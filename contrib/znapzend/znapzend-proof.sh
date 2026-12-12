#!/usr/bin/env bash
# znapzend-proof.sh <plans> <start epoch> — the arrival proof of the server's nightly znapzend round (nixbackup.backups.znapzend): every
# dataset of every declared plan took a snapshot in THIS round, and for a replicated plan the mirror holds that very snapshot.
# znapzend itself exits 0 when it skips a destination, so its exit code proves nothing (seen with zvol-push).
# <plans>: one line per plan, `<source> <mirror or -> <recursive on|off>`. A dataset inside a recursive plan with
# org.znapzend:enabled=off (and everything below it) is excluded by the plan itself and not checked.
set -uo pipefail
plans=$1 start=$2
bad=0 n=0 m=0
while read -r src dst rec; do
  [ -n "$src" ] || continue
  if ! zfs list -H -o name "$src" >/dev/null 2>&1; then echo "znapzend proof: the planned source $src does not exist" >&2; bad=1; continue; fi
  depth=(-d 0); [ "$rec" = on ] && depth=(-r)
  while IFS=$'\t' read -r ds enabled; do
    [ "$enabled" = off ] && continue
    snap=$(zfs list -H -o name -t snapshot -s creation -d 1 "$ds" | grep -E '@[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$' | tail -n 1)
    if [ -z "$snap" ] || [ "$(zfs get -Hp -o value creation "$snap")" -lt "$start" ]; then
      echo "znapzend proof: $ds took no snapshot in this round (newest: ${snap:-none})" >&2; bad=1; continue
    fi
    n=$((n + 1))
    [ "$dst" = - ] && continue
    mirror=$dst${ds#"$src"}
    if zfs list -H -o name "$mirror@${snap#*@}" >/dev/null 2>&1; then m=$((m + 1))
    else echo "znapzend proof: the mirror $mirror lacks ${snap#*@}" >&2; bad=1; fi
  done < <(zfs get -H -o name,value "${depth[@]}" -t filesystem,volume org.znapzend:enabled "$src")
done <"$plans"
echo "znapzend proof: $n datasets snapshotted in this round, $m of them present in their mirrors"
exit "$bad"
