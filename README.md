# czfs — storage for the VM/GPU system

`czfs` is the storage software behind `nixstorage`'s declarations: dataset
shape convergence, ownership convergence, instance disks and a read-only
partition-layout check. The crate is both a library (`czfs`) and a binary
(`czfs`). A pass only computes a plan; every action runs only when `--apply`
is given.

In the family, `czfs` depends on the `cdrv` crate for the shared event and
disk types, implements the `cdrv::DiskReset` trait, consumes declarations
rendered by `nixstorage`, and leaves identity resolution (a `nixiam` name to a
uid/gid) in the Nix declaration. The ownership reconciler is a port of
`nixstorage`'s `reconcile.sh`; the layout check is a port of
`layout-verify.sh`.

## The `czfs` command

```text
czfs plan converge --decl <PATH> --state <PATH> [--apply]
czfs plan reset <INSTANCE> --state <PATH> [--apply]
```

| Command | Argument | Type | Required | Default | Meaning |
| --- | --- | --- | --- | --- | --- |
| `plan converge` | `--decl` | path | yes | — | the nixstorage-style declaration, as JSON |
| `plan converge` | `--state` | path | yes | — | recorded ZFS and filesystem observations |
| `plan converge` | `--apply` | flag | no | off | execute the planned actions |
| `plan reset` | `<INSTANCE>` | string | yes | — | the instance whose disk to reset |
| `plan reset` | `--state` | path | yes | — | recorded observations and the instance disk binding |
| `plan reset` | `--apply` | flag | no | off | execute the planned actions |
| all | `-h`, `--help` | flag | no | — | print help and exit |
| all | `-V`, `--version` | flag | no | — | print the version and exit |
| all | `help [COMMAND]...` | subcommand | no | — | print help for a command |

The binary reads no environment variables and defines no cargo features.

Behaviour:

- Every planned command is printed to standard output, one per line, rendered
  shell-style by `Action::render`.
- Every event is printed to standard error as one JSON object per line.
- Without `--apply`, the trailing summary is
  `czfs: N action(s) planned; nothing runs without --apply`.
- With `--apply`, the actions run in order through `CommandRunner` and the
  summary is `czfs: applied N action(s)`.
- An error is printed as `czfs: <error>` and the process exits non-zero;
  success exits zero.
- `plan reset` fails with an unknown-instance error when the state file has no
  binding for that instance.

### Example

```sh
# Plan convergence from the synthetic fixtures; nothing is executed.
czfs plan converge --decl fixtures/declaration.json --state fixtures/state.json

# Plan a reset of one instance to its @clean snapshot.
czfs plan reset example-vm --state fixtures/state.json

# Same reset, executed.
czfs plan reset example-vm --state fixtures/state.json --apply
```

The `--state` document carries what a live host would report: `zfs get -j`,
`zfs list -j`, `lstat`-like path entries and the instance disk bindings. A
deployment produces it from its own host and instance table; the fixture in
`fixtures/state.json` is the shape with synthetic names.

## Declaration document (`--decl`)

Top-level object; every key is optional and defaults to empty.

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `classes` | object: name → class | `{}` | dataset classes, by name |
| `datasets` | object: full ZFS name → dataset | `{}` | datasets, keyed by full ZFS name |
| `reconciler` | object | empty | ownership and top-directory mode |

`classes.<name>`:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `recordsize` | string | absent | the class's `recordsize` |
| `compression` | string | absent | the class's `compression` |
| `properties` | object: name → string | `{}` | any other `zfs set`-able property |

`datasets.<name>`:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `class` | string or `null` | `null` | class to converge to; `null` declares the dataset but leaves it out of property convergence |
| `children` | `"ignore"`, `"inherit"` or `"reconcile"` | `"ignore"` | how children are treated; only `reconcile` descends and re-applies the class on every run |

`reconciler`:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `roots` | object: absolute path → owned | `{}` | tree roots |
| `leaves` | object: absolute path → owned | `{}` | app leaves |
| `prune` | array of absolute paths | `[]` | subtrees no recursive pass may descend beneath |

`owned` (a root or leaf value):

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `uid` | integer (u32) | required | the uid the path converges to |
| `gid` | integer (u32) | required | the gid the path converges to |
| `mode` | string, octal (`"2750"`, `"0750"`, `"0o750"`) | required | the top-directory mode; bits above `0o7777` are refused |
| `reconcile` | boolean | `true` | `false` keeps the path declared and reported but never touched, and adds it to the prune list |
| `recurse` | boolean | `false` | sweep ownership through every file beneath a root; leaves are swept recursively regardless |

Convergence rules:

- Shape sets only properties that are not `local` or whose value differs, so
  an inherited property is set on the dataset itself. Size properties
  (`recordsize`, `volblocksize`, `recsize`, anything ending in `quota` or
  `reservation`) are compared in bytes, so `32K` equals `32768`.
- A declared dataset that does not exist is reported as drift and never
  created.
- Names in `class` must exist in `classes`, and a class may not declare the
  same property twice with different values; both are declaration errors.
- Roots are processed first, then leaves shallowest-first (by path length,
  then lexicographically).
- `chown -h uid:gid` lists only mis-owned paths; a non-recursive root that is
  mis-owned gets a single-path `chown -h`.
- `chmod <mode>` applies to the declared top directory only, never
  recursively.
- Absent or non-directory paths are reported and never created. A malformed
  mode fails the whole pass before any action is planned.

## State document (`--state`)

Top-level object; every key is optional and defaults to empty.

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `datasets` | ZFS JSON document | `{}` | as `zfs get -j` reports it |
| `snapshots` | ZFS JSON document | `{}` | as `zfs list -j -t snapshot` reports it |
| `paths` | object: absolute path → path entry | `{}` | `lstat`-like metadata |
| `instances` | object: name → instance disk | `{}` | instance disk bindings |

A ZFS JSON document has the shape `{"datasets": {"<name>": {"name": <string?>,
"properties": {"<property>": {"value": <string>, "source": <string?>}}}}`.
`source` is `local`, `default`, `inherited from ...`, `none` or `-`. Other
keys, such as `output_version`, are ignored.

`paths.<path>`:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `uid` | integer (u32) | required | owning uid |
| `gid` | integer (u32) | required | owning gid |
| `mode` | string, octal | required | mode bits |
| `dir` | boolean | `false` | whether the path is a directory |

`instances.<name>`:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `instance` | string | required | the instance id |
| `dataset` | string | required | the instance's dataset (a clone of the base) |
| `base` | string | required | the base image the instance was cloned from |
| `save_image` | path | absent | the libvirt managed-save image, when one is kept |

## Library

The crate forbids unsafe code (`#![forbid(unsafe_code)]`) and has no cargo
features.

| Item | Kind | Purpose |
| --- | --- | --- |
| `czfs::converge` | fn | shape, then ownership, from one `Declaration`; returns `ConvergePlan` |
| `ConvergePlan`, `ConvergeReport` | structs | the planned actions plus `ShapeReport` and `OwnershipReport` |
| `Declaration`, `ShapeClass`, `ShapeDataset`, `Reconciler`, `Owned`, `Children` | structs/enum | the declaration document (`czfs::decl`) |
| `decl::parse_mode` | fn | parse an octal mode string |
| `disks::CLEAN` | const | `"clean"`, the snapshot name an instance boots from |
| `disks::zvol_device` | fn | the 4Kn `BlockDevice` at `/dev/zvol/<name>` |
| `disks::plan_create_zvol` | fn | plan `zfs create -V <size>M -o volblocksize=4096 <name>`; refuses non-4Kn geometry, an empty name or a zero size |
| `disks::plan_clone_image` | fn | plan `zfs clone <base>@clean <target>` then `zfs snapshot <target>@clean`; refuses a missing base, an existing target, a base without `@clean`, a base whose `volblocksize` is not 4096, or base equal to target |
| `disks::plan_snapshot` | fn | plan `zfs snapshot <dataset>@<name>`; the name must be bare |
| `disks::plan_reset` | fn | plan `zfs rollback -r <dataset>@<snapshot>`, then the save-image removal when present; refuses a base image, an absent dataset, an origin other than `<base>@clean`, or a missing snapshot |
| `InstanceDisk`, `DiskResetter` | structs | the per-instance disk binding; `DiskResetter` implements `cdrv::DiskReset` |
| `save::plan_remove_worthless` | fn | an `rm -f` for a save image a rollback makes worthless, or `None` |
| `save::plan_after_restore`, `save::RestoreOutcome` | fn/enum | keep a failed restore's image and raise `save.failed_restore`; remove a leftover image after a successful restore |
| `shape::converge`, `ShapeReport`, `PropertyChange` | fn/structs | dataset property diff and the `zfs set` calls |
| `owner::converge`, `OwnershipReport`, `OwnershipChange` | fn/structs | ownership and mode diff and the `chown`/`chmod` calls |
| `layout::verify`, `LayoutDecl`, `LayoutTarget`, `LayoutPartition` | fn/structs | the read-only partition-table check |
| `layout::PartitionTables`, `layout::CommandSfdisk`, `SfdiskTable`, `TableRead` | trait/structs | partition-table observation; `CommandSfdisk` runs `sfdisk --json` |
| `layout::LayoutReport`, `TargetReport`, `Check` | structs | the verification result |
| `zfs::Zfs`, `zfs::CommandZfs`, `ZfsJson`, `PropertyValue`, `PropertyMap`, `PropertySets` | trait/structs | ZFS observation; `CommandZfs` runs `zfs get -j -p [-r]` and `zfs list -j` |
| `fs::Fs`, `fs::RealFs`, `fs::FileMeta` | trait/structs | filesystem observation through `lstat` |
| `plan::Action`, `plan::Plan`, `plan::Runner`, `plan::CommandRunner` | structs/trait | one argv, a list of actions plus events, and the executor |
| `fixture::FixtureState`, `FixtureMeta`, `FixtureZfs`, `FixtureFs`, `FixtureTables`, `RecordingRunner` | structs | fixture-backed observations and a recording runner |
| `units::parse_size` | fn | parse a ZFS size (`32K`, `1M`, `4096`, `1T`, ...) into bytes |
| `Error`, `Result` | enum/alias | every failure and refusal |

### Events

The library emits these event names through `cdrv::EventLog`, with source
`cdrv::Source::Czfs`:

| Event | Severity | When |
| --- | --- | --- |
| `dataset.drift` | warn | property drift, a missing dataset, ownership or mode drift, an absent path |
| `dataset.converged` | info | a dataset or path already matched, or a carve-out |
| `disk.created` | info | a zvol is planned |
| `image.cloned` | info | a base image is cloned |
| `snapshot.created` | info | a snapshot is planned |
| `disk.reset` | info | a rollback is planned |
| `save.removed` | info | a leftover save image is removed |
| `save.failed_restore` | error | a restore failed and its image is kept |
| `layout.verified` | info | a target matched, or no targets were declared |
| `layout.drift` | error | a target did not match |

## Layout declaration

Layout verification is a library interface only; the binary has no layout
subcommand. `LayoutDecl` is a JSON document:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `toleranceMiB` | integer (u64) | `1` | allowed difference, in MiB, between a declared and a reported partition size |
| `targets` | object: name → target | `{}` | declared devices |

`targets.<name>`:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `device` | path | required | the live device; it must start with `/dev/disk/by-` |
| `sectorSize` | integer (u32) | `4096` | the sector size the layout was built for |
| `partitions` | array | `[]` | the partitions, in on-disk order |

`partitions[]`:

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `name` | string | required | the GPT partition name |
| `typeGuid` | string | required | the GPT type GUID, compared case-insensitively |
| `sizeMiB` | integer (u64) or `null` | `null` | the size in MiB; `null` is not asserted (the last partition that consumes the remainder) |

`verify` checks, per target, the sector size, the partition count, and then
each partition's name, type GUID and size within the tolerance. A device path
outside `/dev/disk/by-*` fails the `device` check without being resolved; an
absent device is skipped. It only reads (`sfdisk --json`); it plans no
actions.

## Safety rules

- Convergence never creates or destroys a dataset; an absent dataset is
  reported as drift and left alone.
- No dataset or snapshot is ever destroyed. A reset is `zfs rollback -r` on
  the instance's own dataset, and a dataset whose origin is not the declared
  base's `@clean` is refused, so a base image is never a rollback target.
- A zvol is created only with logical 4096 and physical 4096; 512 and 512e
  are refused, never substituted.
- Layout verification writes nothing to a block device.
- Ownership never follows a symlink (`chown -h`), and `chmod` is never
  recursive.
- The repository holds no host data: pool, dataset, device and path names in
  fixtures and tests are synthetic, and identity resolution stays in the Nix
  declaration.

## Build and test

The crate uses Rust edition 2024 and a stable toolchain (`.prototools` pins
`rust = "stable"`); `Cargo.toml` sets `unsafe_code = "forbid"` and the
dependencies are `cdrv` (git), `clap`, `serde`, `serde_json` and `thiserror`.

CI is declared in `.ci/ccid.toml`: the `rust` check has the cargo actions
`fmt`, `test` and `clippy`, and the `verify` job runs `.ci/run-cached.sh`.
The generated Forgejo workflows are `.forgejo/workflows/ci.yml` (the `verify`
job) and `.forgejo/workflows/portable-paths.yml`. `deny.toml` sets the
dependency-license policy.

The corresponding local commands are:

```sh
cargo fmt --all --check
cargo clippy --all-targets -- -D warnings
cargo test
```

Integration tests live in `tests/it/` (entry point `tests/it/main.rs`) and
cover: only drifted properties being set; recursive children; inherited
properties being set locally; size equality across units; an absent dataset
being reported, never created; an undeclared class being a declaration error;
mis-owned-only `chown`; ownership idempotence; top-directory-only `chmod`;
prune and carve-outs; shallowest-first leaves; a malformed mode failing the
pass before any action; 4Kn refusal of 512/512e; clone, snapshot and reset
sequences against a fixture `Zfs`; a base image never being a rollback target;
a clone of another base being refused; the `DiskReset` seam executing a plan;
layout pass, failure and skip; and the save-image rules. No test touches a
pool or a real filesystem.

## Backup helper scripts (`contrib/znapzend`)

`contrib/znapzend/` holds shell helpers around [znapzend](https://www.znapzend.org/): plan
properties synchronised from a manifest, a once-per-slot gate, an arrival proof and a bootstrap of
missing destination datasets. They are kept as they are until each is rewritten into the `czfs`
binary; see [contrib/znapzend/README.md](contrib/znapzend/README.md) for the scripts and their
test.

## Scrub and view helpers (`contrib/scrub`, `contrib/views`)

`contrib/scrub/` holds the scrub-cycle health check of a pool (`zpool-scrub-health.sh POOL...`; settings `TOKENFILE`, `PUSHURL`, `GROUP`, `PASS_MAX_DAYS` and `CYCLE_MAX_DAYS` are required, `PUSHSUFFIX` is optional) and `contrib/views/` the ID-mapped view mount of a dataset (`office-view-mount.sh up|down`). Each has its own README with usage and its test (`bash contrib/scrub/zpool-scrub-health.test.sh`, `bash contrib/views/office-view-mount.test.sh`). Like the znapzend helpers they are kept as they are until each is rewritten into the `czfs` binary.

## Run, release and deployment

Run: `cargo run --release -- plan converge --decl <PATH> --state <PATH>` (a plan only; see above). The `contrib/` scripts run as they are. This repository has no binary release yet: version 0.1.0 is a tag of the source, and the deployment declarations (`nixstorage`) call the tool built from that tag. When a release is published it will follow the family's rule: one static binary plus `SHA256SUMS` on the release page, and a deployment pins its version and checksum without compiling. See [CHANGELOG.md](CHANGELOG.md).

## Further reading

[docs/dataset-encoding.md](docs/dataset-encoding.md): the properties that cannot change after
creation, the encoding classes, converting an existing dataset's normalization, and the
compression and record-size findings behind the declared defaults.

## License

`LGPL-3.0-only WITH LGPL-3.0-linking-exception`; see `LICENSE`.
