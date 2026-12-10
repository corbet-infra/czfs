# Dataset encoding, compression and block size: what is decided at creation

Notes on the ZFS properties that `nixstorage` declares and `czfs` converges, and on the
ones it cannot change afterwards. The findings were verified on OpenZFS 2.3.

`czfs` never creates or destroys a dataset (see the safety rules in the README). Everything
below that needs a recreate is therefore a procedure for an operator, written down so that
the declaration can name the right class on the first try.

## Properties that cannot be changed after creation

Only these are read-only once a dataset exists, so only these force a recreate:

| Property | Applies to |
|---|---|
| `casesensitivity` | filesystems |
| `normalization` | filesystems |
| `utf8only` | filesystems |
| `encryption` | filesystems and zvols |
| `volblocksize` | zvols |

`zfs set` answers `'<prop>' is readonly` for each of them. Everything else can be changed in
place and takes effect for new writes: `acltype` (so `nfsv4` and `posix` are interchangeable
without a copy), `xattr`, `dnodesize`, `recordsize`, `compression`, `checksum`, `copies`,
`atime`.

## Encoding classes

| Class | `casesensitivity` | `normalization` | `utf8only` | `acltype` | For |
|---|---|---|---|---|---|
| content | `mixed` | `formC` | `on` | `nfsv4` | human files shared across platforms: audio, pictures, video, documents, shares |
| system | `sensitive` | `none` | `off` | `posix` | names that must stay byte-exact: Nix stores, Kubernetes volumes, object-store keys, databases, backups |
| foreign | `mixed` | `formC` | `on` | `nfsv4` | content that also carries `encryption=aes-256-gcm` |

Every other property is copied from the source's local values, never invented.

Unicode normalization has to be a filesystem property. SMB and NFS cannot normalize names, and
a macOS client writes decomposed (NFD) names while most other systems write composed (NFC)
ones, so the same file name can exist twice. `normalization=formC` folds both to one name at
the filesystem; `casesensitivity=mixed` keeps Linux case-sensitive locally and lets a future
SMB server be case-insensitive. `formC` forces `utf8only=on`, which rejects non-UTF-8 names:
fine for opaque or UTF-8 data, wrong for a raw tree of arbitrary foreign names.

### Where a dataset stays byte-exact on purpose

- **A tool that owns normalization itself.** A synchronisation tool that reconciles NFD and
  NFC in its own index loops or creates conflict copies when the filesystem normalizes
  underneath it, and `utf8only=on` drops peer names that are not UTF-8. Live bidirectional
  sync means the application owns normalization.
- **Object-store keys and orchestrator state.** Keys must round-trip bit-exact.
- **Zvols.** They have no file names, so the class is irrelevant.
- **The reverse case.** An application that normalizes names to NFC (some groupware does)
  is better served by `formC`: the filesystem then agrees with the application.

## Changing normalization of an existing dataset

`zfs send | zfs recv` cannot do it: `normalization` is structural in the stream. `recv -o
normalization=...` fails with `invalid property`, and receiving into a pre-created `formC`
dataset reverts to the source's value. The only way is a file-level copy (`rsync`) into a
dataset created fresh with the target encoding. `rsync` carries file data but no dataset
properties, so the properties have to be rebuilt:

| Source property | Handling |
|---|---|
| local or received (`compression`, `recordsize`, `xattr`, `primarycache`, `copies`, `dnodesize`, user properties, ...) | replayed at `zfs create -o`; `recordsize` and `compression` must be set at creation so the new data is laid out correctly |
| `readonly`, `canmount`, `quota`, `refquota`, `reservation`, `refreservation` | set only after the copy is verified: at creation they would stop the copy (a read-only dataset, a dataset that does not mount, `EDQUOT` halfway) |
| the four encoding properties | overridden to the target class |
| inherited | inherit again from the unchanged parent |
| computed (`used`, `referenced`, `creation`, ...) | cannot be copied by anything |
| encrypted datasets, zvols | refused, not guessed: key handling and block devices need their own procedure |

A sound sequence, proven against the two failure modes that bit a first version (a busy
unmount, and a flattened tree):

1. Unmount the subtree deepest-first, so the rename is pure metadata.
2. Rename the root to `<root>_old` (untouched backup), then re-home the old tree under one
   park directory outside the new tree.
3. Create the root and every child fresh with the target encoding and the preserved
   properties.
4. `rsync -aHAXx` per dataset. `-x` keeps each copy on one filesystem so the tree is rebuilt
   as a tree instead of flattened into its root.
5. Verify each dataset: a checksum of the sorted path set, a checksum-mode `rsync -cn
   --delete` itemized diff that reports zero changes, and the encoding properties themselves.
6. Only then destroy `<root>_old`, and keep it when it carries snapshots, because a
   file-level copy cannot reproduce them. On any failure keep it; if a `create` fails, destroy
   the partial new tree and restore the original.

Two starting states are accepted per dataset: pristine `normalization=none`, or already
`formC` with the wrong `casesensitivity` (both creation-time properties, so the recreate is
identical). Anything else is refused. Verification asserts `casesensitivity=mixed` as well as
`normalization=formC`.

### Re-parenting instead of copying

A parent that sits over a live zvol cannot be converted by `rsync`: a zvol cannot be copied
file by file, and a copy would drop the children's snapshots. Recreate only the parents and
move the children under them with `zfs rename`, which is metadata-only and keeps data,
properties and snapshots:

1. Stop whatever uses the zvol and wait for its users to finish; never force.
2. Unmount the datasets of the tree, then rename the root to `<root>_old`.
3. Create the parents fresh with the target encoding, keeping the properties of the old
   root that you want.
4. `zfs rename` each child from `<root>_old/...` to `<root>/...`.
5. Destroy `<root>_old` only after asserting it has been drained to empty shells.

### A dataset that reports busy and has no mounts

`zfs destroy` can answer `busy` for a dataset that appears in no host mount table: a
container's mount namespace (and the namespaces of the pods in it) can hold the mount from
before a rename. Stopping the container that inherited the stale mount table releases it;
no lazy-unmount is needed.

## Compression

Three values cover everything, chosen by compressibility:

| Value | Use for |
|---|---|
| `lz4` | content that is already compressed or random: model weights, encoded video, MP3/AAC, JPEG/PNG/HEIC, already-compressed backup streams |
| `zstd` (level 3) | compressible content that is written often, where a high level would be paid on every write: uncompressed audio, layered or vector images |
| `zstd-19` | compressible, write-once archives: documents, source archives, database dumps |

Why not a ladder of levels:

1. **High levels are not free on incompressible media.** ZFS's early abort skips an expensive
   level only when a cheap first pass finds almost nothing, which holds for pure random data
   but not for MP3, FLAC or JPEG: they carry enough structure (headers, frame sync, silence)
   to pass the first pass. `zstd-19` then runs its deep search, finds less than the 12.5 %
   needed to keep the block compressed, and stores it raw at ratio 1.00 after the CPU was
   spent. A copy of such data was CPU-bound with the compression threads saturated, not
   disk-bound.
2. **The level's cost is large and the gain small.** On a 16-core desktop CPU a single
   thread of `zstd-19` ran at 4 to 21 MB/s; multi-core scaling is sub-linear (about 10x at 16
   threads) and ends near 50 MB/s on hard data, against 466 MB/s for `zstd-12`, which kept
   about 99 % of the ratio.
3. **The disk is the ceiling.** On a RAID-Z1 hard-disk pool of roughly 500 MB/s, `zstd-12`
   is the highest level that costs nothing visible; beyond it only CPU is traded for
   throughput the disks cannot take. On a much faster SSD pool be more cautious, not less.

Setting `compression` affects future writes only, so already-compressed data needs no
rewrite. Measure the actual delta before rewriting anything: mixed, already well compressed
data (a synchronised folder at 1.51x) came out at the same ratio with `zstd-3` as with
`lz4`, and a 4M record size made it larger.

## Record size

ZFS keeps a record compressed only if it saves at least 12.5 %. In theory content that
varies inside a file (PDFs with images) wants small records, because a big record averages
the file under the threshold and is stored raw, and content that is uniform per file (video,
large archives) wants large ones, with more context and less metadata.

Two lessons from getting this wrong:

- **Samples lie; measure the whole dataset.** A 3 GB sample of a document dataset showed
  a 2.5x gain at 128K over 16M. The full rewrite showed the opposite (1.06x against 1.22x),
  because the dataset was half incompressible audio and the sample was PDF-dense. A
  non-random sample mis-weights the byte composition.
- **`send | recv -o recordsize=N` only re-blocks downward.** The stream carries the source's
  block size; `recv` can split a big record into smaller ones but cannot merge small records
  back up, so raising `recordsize` that way silently changes the property and not the data.
  To change the block size in either direction, rewrite at file level with `rsync` into a
  fresh dataset created with the target `recordsize`.

Torrent-style random piece writes are the exception that wants small records on the hot
tier (16K matches the client's writes and avoids read-modify-write) and a modest one on the
cold tier (128K bounds the read amplification of seeding: serving 16K blocks, a 4M record
is read in full 256 times, a 128K record eight times).
