#!/usr/bin/env bash
# znapzend-slot.sh — run znapzend once per scheduled slot, however often the timer elapses.
#
#   znapzend-slot.sh check STAMP HH:MM:SS   ExecCondition=: exit 0 = run, exit 1 = skip (a skipped start is not a failure)
#   znapzend-slot.sh done  STAMP            ExecStopPost=: record a run that ended in success (never fails)
#   znapzend-slot.sh ran   STAMP            a FOLLOWER's ExecCondition= (services.znapzendBackup.afterSlotRun): exit 0 only when znapzend's last
#                                           activation was a round of the slot (timer-started and due) that ran its main process and succeeded
#
# The slot is the most recent HH:MM:SS (the timer's OnCalendar time of day) that is not in the future. A run is due when no run has
# ended in success since the slot began. The stamp is the file STAMP; its modification time is the end of the last successful run.
#
# WHY: a switch (a converge) made znapzend.timer elapse out of schedule: once at 08:47:30, in the middle of the activation, the
# timer fired five and a half hours after the 03:00 run had succeeded; a burst of Persistent calendar timers at a switch's activation is
# seen again at 22:31:32 (fstrim, the OpenBao backup and others). The unit itself is never restarted by a switch (X-RestartIfChanged=false,
# X-StopIfChanged=false). The extra run began at 08:49 and, with the old pre-start, died on the start timeout. With this guard such an
# elapse is a no-op, while the cases that must run still do:
#   * the scheduled elapse after a night's success: a new slot has begun, so it runs;
#   * Persistent catch-up after the box was down at the slot time: the last success predates the slot, so it runs;
#   * a retry after a failed run (nothing recorded): the next elapse of any kind runs;
#   * a start by hand (no $TRIGGER_UNIT, which systemd sets only for a timer- or path-activated start): always runs.
#
# A BACKUP IS NEVER SKIPPED BY MISTAKE: ExecCondition reads every exit status from 1 to 254 as "skip", so only an explicit "not due"
# (status 3 inside, mapped to 1 at the end) skips; a crash, a missing tool or an unreadable stamp runs the backup, with a warning.
# The wording of the lines avoids the patterns of the znapzend-journal row.
#
# THE FOLLOWERS (`ran`): OnSuccess= fires also for a start that ExecCondition skipped (systemd counts a skip as success: once at 14:41:38 a
# switch's elapse was skipped here and both daily golden image updates started in daytime) and for a round started by hand. So `check` writes
# the activation's INVOCATION_ID into SLOT-RUN (beside STAMP) when it lets a TIMER-started round run, and `ran` lets a follower start only when
# that id is znapzend's current InvocationID and this activation's main process exited 0 after the activation began. Anything else, a failure
# to read included, skips the follower (status 1): skipping a follower is safe, starting one at the wrong time is not.
set -uo pipefail

cmd=${1:-}
stamp=${2:-}

# 0 = due, 3 = not due, anything else = the check itself failed. No `set -e`: every step is handled.
due() {
  local runat=$1 now slot last
  [ -n "$runat" ] && [ -n "$stamp" ] || return 9
  now=$(date +%s) || return 9
  slot=$(date -d "today $runat" +%s) || return 9
  if [ "$slot" -gt "$now" ]; then slot=$(date -d "yesterday $runat" +%s) || return 9; fi
  last=0
  if [ -e "$stamp" ]; then last=$(stat -c %Y "$stamp") || return 9; fi
  if [ "$last" -ge "$slot" ]; then
    echo "znapzend slot: not due, the slot of $(date -d "@$slot" '+%F %T') already has a completed run (ended $(date -d "@$last" '+%F %T'))"
    return 3
  fi
  if [ "$last" -gt 0 ]; then
    echo "znapzend slot: due, the last completed run ended $(date -d "@$last" '+%F %T'), the slot began $(date -d "@$slot" '+%F %T')"
  else
    echo "znapzend slot: due, no completed run is recorded, the slot began $(date -d "@$slot" '+%F %T')"
  fi
  return 0
}

slotrun=${stamp%/*}/slot-run

case $cmd in
  check)
    [ -n "${TRIGGER_UNIT:-}" ] || exit 0
    rc=0
    due "${3:-}" || rc=$?
    [ "$rc" -ne 3 ] || exit 1
    [ "$rc" -eq 0 ] || echo "<4>znapzend slot: the check ended with status $rc; the run goes on" >&2
    # a round of the slot: its followers may start after it (`ran`); a failed write only keeps them from starting
    if [ -n "$stamp" ] && [ -n "${INVOCATION_ID:-}" ]; then
      printf '%s\n' "$INVOCATION_ID" > "$slotrun.new" 2>/dev/null && mv -f "$slotrun.new" "$slotrun" 2>/dev/null \
        || echo "<4>znapzend slot: $slotrun could not be written; the followers of this round will not start" >&2
    fi
    exit 0
    ;;
  ran)
    unit=${ZNAPZEND_UNIT:-znapzend.service}
    show() { systemctl show -P "$1" "$unit"; }
    inv=$(show InvocationID 2>/dev/null) || inv=
    mark=$(head -n1 "$slotrun" 2>/dev/null) || mark=
    if [ -z "$inv" ] || [ "$mark" != "$inv" ]; then
      echo "znapzend slot: the last activation of $unit was no round of the slot (skipped, or started by hand): its followers do not start"
      exit 1
    fi
    started=$(show InactiveExitTimestampMonotonic 2>/dev/null) || started=
    ended=$(show ExecMainExitTimestampMonotonic 2>/dev/null) || ended=
    status=$(show ExecMainStatus 2>/dev/null) || status=
    result=$(show Result 2>/dev/null) || result=
    if [ "$result" != success ] || [ "$status" != 0 ] || ! [ "${ended:-0}" -ge "${started:-0}" ] 2>/dev/null || [ "${ended:-0}" = 0 ]; then
      echo "znapzend slot: the round of the slot did not end in success (result '$result', status '$status'): its followers do not start"
      exit 1
    fi
    echo "znapzend slot: the round of the slot ran and succeeded (invocation $inv): the followers start"
    exit 0
    ;;
  done)
    if [ "${SERVICE_RESULT:-}" = success ] && [ "${EXIT_STATUS:-}" = 0 ]; then
      if touch "$stamp"; then echo "znapzend slot: run completed"; else echo "<4>znapzend slot: the run completed but $stamp could not be written" >&2; fi
    fi
    exit 0
    ;;
  *)
    echo "znapzend-slot.sh: usage: check STAMP HH:MM:SS | done STAMP | ran STAMP" >&2
    exit 255
    ;;
esac
