# contrib/znapzend

Shell tools around [znapzend](https://www.znapzend.org/) for a host whose backup plans are
declared rather than set by hand. The deployment (units, timers, the plan manifest) lives in the
deployment repository; these scripts are the logic it runs. They are moved here as they are and
are candidates for a rewrite into the `czfs` binary, one script at a time, with the tests below
as the contract.

| File | Use |
|---|---|
| `znapzend-sync.sh MANIFEST` | Brings the `org.znapzend:*` plan properties of the host to their declaration with one atomic `zfs set` per dataset, touching only what differs. `MANIFEST` has one `<dataset><TAB><zetup file>` line per plan; a zetup file is `znapzendzetup export` output. `ZNAPZEND_SYNC_DRYRUN=1` only compares and prints. `ZNAPZEND_SYNC_POOLS` (space-separated pools whose stored plans are read) is required. Needs `zfs`, `znapzendzetup`. |
| `znapzend-slot.sh check STAMP HH:MM:SS`, `done STAMP`, `ran STAMP` | Runs znapzend once per scheduled slot however often its timer elapses: `check` is the `ExecCondition=` of znapzend (exit 1 = skip); `done` is its `ExecStopPost=` and records a successful run; `ran` is the `ExecCondition=` of a follower unit and lets it start only after a real, successful round of the slot. |
| `znapzend-proof.sh PLANS START` | The arrival proof of a znapzend round: every dataset of every plan took a snapshot in this round, and every mirror holds that snapshot. |
| `znapzend-bootstrap.sh` | Seeds every destination dataset that does not exist yet (znapzend's own creation does not), then pushes one verdict to a status endpoint. Environment: `ZB_TOKENFILE`, `ZB_PUSHURL`, `ZB_PUSHSUFFIX`, `ZB_GROUP` (required), `ZB_BUDGET` (seconds, default four hours), `ZB_SRCPOOL` (the pool whose plans are seeded), `ZB_DSTKEY` (the part after `dst_` in `org.znapzend:dst_<key>`) (all required, no defaults), `ZB_MANIFEST`, `ZB_EXCLUDES`. |
| `znapzend-bootstrap.test.sh [SCRIPT]` | The behaviour of `znapzend-bootstrap.sh` against a stub `zfs` and a stub `curl`. |

The pool names and the destination key are settings; a script whose setting is unset exits non-zero
before it touches anything.

## Check

```sh
bash contrib/znapzend/znapzend-bootstrap.test.sh
```
