# contrib/scrub

The scrub-cycle health check of a ZFS host whose scrubs advance only in idle windows. The deployment (unit, timer, the pools,
the deadlines and the status endpoint) lives in the deployment repository; this script is the logic it runs. It is moved here
as it was and is a candidate for a rewrite into the `czfs` binary, with the test below as the contract.

| File | Use |
|---|---|
| `zpool-scrub-health.sh POOL...` | Judges each pool from `zpool status -j`: clean (ONLINE, no data or scan errors), a pass in flight younger than `PASS_MAX_DAYS`, the last finished pass younger than `CYCLE_MAX_DAYS`; a running resilver is not judged. Pushes one verdict row (the AND of all pools) to a status endpoint. Environment (all required except `PUSHSUFFIX`, which may be empty): `TOKENFILE`, `PUSHURL`, `PUSHSUFFIX`, `GROUP`, `PASS_MAX_DAYS`, `CYCLE_MAX_DAYS`. Always exits 0. |
| `zpool-scrub-health.test.sh [SCRIPT]` | The behaviour of `zpool-scrub-health.sh` against a stub `zpool`, `curl` and `date`. |

## Check

```sh
bash contrib/scrub/zpool-scrub-health.test.sh
```
