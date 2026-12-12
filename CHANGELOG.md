# Changelog

## Unreleased

- `contrib/znapzend`: the source pool and destination key are settings (`ZB_SRCPOOL`, `ZB_DSTKEY`, `ZNAPZEND_SYNC_POOLS`), unset means exit before any change; tests use neutral pool names.
- CI also runs the scrub and views helper tests.

## 0.1.0 (tag; no binary release yet)

- `czfs plan converge` and `czfs plan reset`: dataset shape and ownership convergence, instance disks, the partition-layout check.
- `contrib/znapzend`, `contrib/scrub`, `contrib/views`: the shell helpers, each with its test.
