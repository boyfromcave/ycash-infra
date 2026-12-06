# Testnet state bundle, format v1 (`ycash-state/1`)

## In plain words

A new node normally spends hours downloading and checking the whole chain before it is useful. A
**state bundle** is a packed copy of a node's working files, taken at an agreed block, so that a new
node can start in minutes instead. Because nobody should have to trust whoever made the copy, every
bundle comes with short **statements**: two different node programs (the current Ycash node and the
older Ycash line) each sync the chain on their own, stop at the same block, and write down
fingerprints of everything they hold there. The bundle is published only when those statements are
identical, and a node started from the bundle can check the same fingerprints itself. This page says
exactly how a bundle is laid out, so that the program that makes bundles (the snapshotter in
`charts/ycash-testnet`) and the programs that use them (`ycash-bootstrap`, `verify.py` here) agree on
every byte. It parallels the history bundle's page, [`../prefix/FORMAT.md`](../prefix/FORMAT.md).

A change to anything under "Contract" is a new format version (`ycash-state/2`), never an edit of v1.

## Where it sits

Workspace testnet plan §4.0 (two layers: an immutable prefix, a rolling state bundle), §4.1 (this
bundle), §4.2 (why it can be trusted), §4.3 (how it is produced). The prefix bundle holds blocks only
and never changes; a state bundle holds a whole ycash6 datadir at a height `H_B` above the fork and is
made again for each release candidate (and by the daily CronJob in between).

## Contract

**Producer and line.** A bundle is a datadir of the **ycash6** line (`line: "ycash6"`). A ycash-dd node
does not start from it (the two lines' on-disk formats are not promised to agree, plan §4.1); ycash-dd
nodes sync from peers, which is what makes them independent verifiers.

**Network.** One of the testnets of plan Revision 3, named by its datadir: `testnet-yb-fast`,
`testnet-yb-slow`, `testnet-legacy` (`network`); `profile` is the matching `-testnetprofile` (`fast`,
`slow`, `legacy`). The same layout serves `main` later (plan §4.4, N7).

**Height.** `H_B` is a multiple of 1,440 at least 1,000 blocks below the tip when it is picked, and at
least 510,248 (the fork; below it the prefix bundle is the layer). A manual bundle before a release
candidate may name any height above the fork.

**Files.** One directory per bundle:

| File | What |
|---|---|
| `ycash6-<network>-<H_B>-<flavour>.tar.gz` | the datadir, below |
| `manifest.json` | the description, below |
| `statement-<verifier>.json` | one per verifier: `ycash6` (the tarball itself, started offline) and `ycash-dd` (an independent node), at least two |
| `SHA256SUMS` | `sha256sum` format (`<hex>  <name>`) over every other file, sorted bytewise by name |

**Tarball contents.** Every entry is under `<network>/` (the network's directory inside a datadir, so
the tarball extracts into a datadir as is):
- `<network>/blocks/` (block files `blk*.dat`, undo files `rev*.dat`, `blocks/index/`),
  `<network>/chainstate/`, `<network>/vaults/`, `<network>/yellowback/` (the last two when the node has
  them);
- flavour **`full`**: without `blocks/insight-index/`; flavour **`full-insight`**: with it (for
  `-insightexplorer` / `-lightwalletd` nodes such as lightwalletd-dd's backend; the producer then ran with
  `-insightexplorer -txindex`, and so must a node restored from it);
- never: `yellowback/carriers.dat`, `database/`, `wallet.dat` (wallet state); `peers.dat`, `banlist.dat`,
  `onion_private_key`, `debug.log`, `.lock`, `ycash.conf`, `paymentdisclosure/`; LevelDB's `LOCK`, `LOG`
  and `LOG.old` in any directory (recreated by the node; `LOG` holds wall-clock times);
- directories and regular files only: no links, no devices, no absolute path, no `..`.

**Tarball encoding.** GNU tar format; one entry per directory and per file, in bytewise order of their
paths (`LC_ALL=C sort`); every header with mtime 0, uid and gid 0, empty user and group names, mode
`u=rwX,go=rX`; then `gzip -n -6`. In GNU tar terms: `tar --create --no-recursion --format=gnu
--numeric-owner --owner=0 --group=0 --mtime=@0 --mode=u=rwX,go=rX -T <sorted list> | gzip -n -6`. This
removes every variance except the files' own bytes, and LevelDB's file layout differs between two nodes
at the same height: **the tarball is reproducible from the same datadir, not from the same chain**.
That is why the statements, not the tarball, carry the agreement (plan §4.2).

**Blocks above H_B.** The producer stops with `-stopatheight=H_B`, so its chain state is exactly at
`H_B`, but its block files may already hold up to about a thousand blocks above `H_B` that it downloaded
and did not connect. A node started from the bundle connects them (they are ordinary blocks of the
same chain). A consumer that compares the state at `H_B` therefore starts the node offline
(`-connect=0 -listen=0 -dnsseed=0`), and when its tip is above `H_B`, runs `invalidateblock` on block
`H_B + 1`, compares, then `reconsiderblock` on the same block before it goes online, so the datadir keeps
no failed-block mark. The snapshotter's checks do exactly this.

**Statement.** A JSON object with these fields (plan §4.2), canonical: UTF-8, sorted keys, 2-space
indent, one trailing newline:

| Field | From the node at `H_B` |
|---|---|
| `network` | the datadir name above |
| `height` | `H_B` |
| `blockhash` | `getblockhash H_B` |
| `chainwork` | `getblockheader <blockhash>`.`chainwork` |
| `utxo_hash_serialized` | `gettxoutsetinfo`.`hash_serialized` |
| `vault_statehash` | `vault_getinfo`.`statehash` (its `dbtip.hash` must be `blockhash`), `null` when the node has no vault database |
| `yed_statehash` | `yed_getstatehash H_B`.`statehash` (its `blockhash` must be `blockhash`), `null` while the node has no YED module (no attestor set, testnet-legacy) |

Every statement of one bundle is **byte-identical**; the producer refuses to finish otherwise.

**Required fields.** A `ycash-state/1` statement carries **exactly** the seven fields above: none may be
left out and none added. A field whose row allows `null` is present with the value `null`, never omitted.
A statement that lacks a field leaves that part of the state unchecked, so the restorer refuses the
bundle (ycash6 `contrib/bootstrap/ycash-bootstrap`, `STATEMENT_FIELDS_BY_FORMAT`: "a … statement must
carry every field the format defines"), and so do `verify.py` (`STATEMENT_FIELDS_BY_FORMAT`) and the
snapshotter, which has no setting to drop one. Every bundle published so far carries all of them.

| Format | Required statement fields |
|---|---|
| `ycash-state/1` | `network`, `height`, `blockhash`, `chainwork`, `utxo_hash_serialized`, `vault_statehash`, `yed_statehash` (7) |
| `ycash-state/2`, `ycash-state/3` | the seven above, plus `finalsaplingroot`, `chainsupply_zat` (9) |

**`manifest.json`.** Canonical as the statement. The statement's fields, plus:

| Field | Value |
|---|---|
| `format` | `"ycash-state/1"` |
| `line` | `"ycash6"` |
| `profile` | `fast`, `slow`, `legacy` (empty for a network without profiles) |
| `version` | the release that produced it, e.g. `6.22.0-rc1` (the node's `getnetworkinfo.subversion` unless the operator names it) |
| `flavour` | `full` or `full-insight` |
| `tarball`, `sha256`, `bytes` | the tarball's name, SHA-256 and size |
| `created` | block `H_B`'s time, `YYYY-MM-DDTHH:MM:SSZ` (UTC): two producers of the same bundle write the same manifest |
| `producer` | `"ycash-infra/snapshotter"` |
| `verifiers` | the statement names, sorted (`["ycash-dd", "ycash6"]`) |

**Signatures.** `SHA256SUMS` is what gets signed (plan §4.2 anchor 3, T-6: the Ycash release minisign key,
from the private deployment's signing workflow; the verifiers' statement keys come with T-9). Signatures
sit beside it as `SHA256SUMS.minisig` and `statement-<verifier>.json.minisig`, and are not listed in
`SHA256SUMS`. v1 bundles may be published unsigned to a staging location first.

**Where it is published.** An object store per network: `<base>/<network>/<H_B>/<file>`, and
`<base>/<network>/latest/manifest.json` for the newest (plan §4.3: S3 behind a CDN); and, when the
operator turns it on, a GitHub release `state-<network>-<H_B>` with the manifest, `SHA256SUMS` and the
statements (the tarball too while it is under GitHub's 2 GiB asset limit).

## Differences from the plan text (§4.1)

- `network` is the datadir name (`testnet-yb-fast`, ...), not `"testnet"`: there are three testnets
  since Revision 3 and the statement must say which one.
- `created` is the block's time, not the wall clock, so the manifest is reproducible.
- `format`, `profile` and `verifiers` are added; the tarball's entries sit under `<network>/` and LevelDB
  `LOCK`/`LOG` files are left out.
- "Blocks above H_B" above: the plan's check (`ycash-bootstrap` step 6) needs the rollback described
  there, because `-stopatheight` stops the chain state, not the block download.

## Checking a bundle

```bash
python3 -I bundles/state/verify.py DIR      # files, hashes, canonical JSON, statements agree, tar entries and headers (any format)
make state-test                             # the snapshotter's steps and verify.py against a stand-in node, offline
```

`verify.py` does not start a node; the state inside the tarball is what the snapshotter's
`restore-check` (and later `ycash-bootstrap`) checks against the statements with a real one.

---

# Mainnet state bundle, format v2 (`ycash-state/2`)

## In plain words

v2 is the same packed datadir as v1, made for **Ycash mainnet** from one machine. v1 cannot hold it
for three reasons:
- mainnet keeps its files at the datadir's root, with no network subdirectory;
- v1 requires a second statement from the other node line (ycash-dd), which takes a separate full
  mainnet sync stopped at the same height. The testnet chart gets that from its `verifier-dd`; a
  single producer cannot;
- v1 has no place for mainnet's own anchors: the block hashes compiled into the node.

v2 adds those anchors instead:
- every compiled ycash6 checkpoint at or below the height;
- a tree hash that ties the tarball, file by file, to the datadir the statement was taken from.

It also adds two statement fields that a different node implementation (kogany) can
reproduce. Producer: `bundles/state/mainnet/` (`supervise.py`, `snapshot.py`; procedure in its README).

## Contract

Everything in v1's "Contract" applies, except what follows.

**Network.** `main` (the testnet names stay allowed). `profile` is empty.

**Tarball contents.** Entries sit under `main/` like any v1 network directory, so a tarball never
spills into the working directory and v1's entry rules are checked unchanged. Because mainnet's files
live at the datadir root (ycash6 `src/chainparamsbase.cpp`: mainnet's `strDataDir` is empty), a
consumer extracts with `tar -xzf <tarball> -C <datadir> --strip-components=1`. The tarball encoding
(entry order, fixed headers, `gzip -n -6`) is v1's. The producer writes the tar stream itself
(Python `tarfile`, GNU format) and pipes it through the host's `gzip -n -6`, so the result is
reproducible from the same datadir with the same tools.

**Height.** Any height. The heights captured and why: `bundles/state/mainnet/README.md`.

**Flavour.** v1's `full` and `full-insight`, with v1's meaning. The flavour is the producer's: a capture
holding `blocks/insight-index/` is packed `full-insight` and never `full` (its `blocks/index/` records the
`txindex` and `insightexplorer` flags, which a restored node checks at start). A `full-insight` tarball
holds at least one file under `main/blocks/insight-index/`. The `ycash6` statement for it is taken by
an offline node with `-experimentalfeatures -insightexplorer -txindex`; its fields are v2's.

**Statements.** At least one statement, and `statement-ycash6.json` is required. A v2 statement
carries v1's seven fields and these two, all nine required (v1's "Required fields"; `chainsupply_zat`
present as `null` when not monitored):

| Field | From the node at `H` |
|---|---|
| `finalsaplingroot` | `getblock <blockhash> 1`.`finalsaplingroot` |
| `chainsupply_zat` | `getblock <blockhash> 1`.`chainSupply.chainValueZat` (`null` when not monitored) |

The `ycash6` statement comes from an APFS copy-on-write clone of the producer's datadir, taken the
moment the node stopped at `H` (`-stopatheight`). That clone is cloned once more and started offline:
no peers, no listening, its own RPC port. Any block above `H` is rolled back on that throwaway copy,
and the fields are read.

Further verifiers (`ycash-dd`, `kogany`) may be added. As in v1, every statement in a bundle is
byte-identical.

**`manifest.json`.** v1's fields with `format: "ycash-state/2"` and
`producer: "ycash-infra/mainnet-snapshot"`, plus:

| Field | Value |
|---|---|
| `commit` | the ycashd commit (`ycashd --version`, e.g. `65cb4ae0f`); `version` is the release (`6.22.0-rc1`) |
| `pins` | `{height: hash}` for every compiled ycash6 mainnet pin at or below `H`: `checkpointData`, the Ycash fork block 570,000, the chain-supply checkpoint block 2,800,000 (ycash6 `src/chainparams.cpp` at 65cb4ae0f; the table is vendored in `verify.py`). Each was read from the node with `getblockhash` and must equal the table |
| `tree_sha256` | SHA-256 over one line `<sha256 of the file>  <path>\n` per regular file of the tarball, in tar order. The producer computes it from the clone while packing; `verify.py --tree` recomputes it from the tarball |
| `treestate` | `"treestate.json"`: `z_gettreestate H` from the same node, canonical JSON, in the bundle directory and in `SHA256SUMS` (the shadow-fork harvest and the kogany sync gate compare it) |
| `purpose` | optional: why this height (e.g. `"proposed shadow-fork height H_S, decided by the Yellowback lead architect on 2026-11-02 (3,079,999)"`) |

**Files.** The tarball, `manifest.json`, the statements, `treestate.json`, `SHA256SUMS`, and nothing
else. Signatures (`*.minisig`) sit beside them and are not listed, as in v1.

**Where it is published.** As v1: `<base>/main/<H>/<file>` and `<base>/main/latest/manifest.json`. A
`full-insight` bundle has its own tree, `<base>/main-insight/<H>/<file>` and
`<base>/main-insight/latest/manifest.json`, so `main/latest` always names a datadir that starts without
the index flags.
`latest` only ever moves to a higher height (`bundles/state/mainnet/publish-s3.sh`).

## What v2 does not prove

The UTXO set hash at `H` comes from one implementation (ycash6). The independent anchors are:
- the compiled pins, on the chain the bundle extends;
- proof of work, checked by the node that restores it;
- the sync gate's block-by-block comparison with kogany (hash, Sapling root, chain supply), when a
  `kogany` statement or a `kogany-state/1` bundle at the same height agrees.

A restoring operator who wants more runs `-reindex-chainstate`, which rebuilds the state from the
bundle's own blocks.

---

# Mainnet state bundle in parts, format v3 (`ycash-state/3`)

## In plain words

The CDN in front of the bundles does not serve one object over 50 GB, and the mainnet `full-insight`
tarball was 41.8 GB at 3,100,949 and grows with the chain. v3 is v2 with the tarball **stored in
parts** of 1 GiB: the same tar stream, cut into consecutive pieces. Nothing else changes. A restore
needs only one part of extra disk (it checks each part, then streams it into one extraction), an
interrupted download costs at most one part, and no object comes near the limit at any chain size.
Design and measurements: workspace `docs/plans/beta3/bundle-parts.md`.

## Contract

Everything in v2's "Contract" applies, except what follows. The kogany formats are unchanged; this
extension is written so that a `kogany-state/3` can adopt it word for word.

**The stream is unchanged; only the storage is cut.** The producer writes exactly the bytes a v2
tarball would hold (the same GNU tar through `gzip -n -6`) and cuts them into consecutive byte ranges.
The parts joined in order are, byte for byte, the tarball a v2 producer writes from the same datadir.
Parts are not separate tar or gzip members, so the encoding, reproducibility and `tree_sha256` are v2's.

**Part names.** `<tarball>.<NNN>`: three decimal digits from `000` (`ycash6-main-3100949-full-insight.tar.gz.000`
... `.039`). At most 1,000 parts. The names sort in stream order and match the restorer's file-name rule
`[A-Za-z0-9][A-Za-z0-9._-]*`.

**Part size.** Every part is exactly `part_bytes` long except the last, which is 1..`part_bytes`. A v3
bundle has at least one part (the producer writes v3 for a bundle of any size). The producer's
`part_bytes` is 1,073,741,824 (1 GiB): far below the CDN's limit, one S3 PUT, under GitHub's 2 GiB
release-asset limit, and the restorer's disk overhead. It is a manifest field: a reader never assumes it.

**`manifest.json`.** v2's fields with `format: "ycash-state/3"`, plus:

| Field | Value |
|---|---|
| `tarball`, `sha256`, `bytes` | v2's meaning, for the **whole stream** (the parts joined). No file of that name is in the bundle or published |
| `part_bytes` | the size of every part but the last (`1073741824`) |
| `parts` | `[{"name": "<tarball>.000", "bytes": n, "sha256": hex}, ...]` in stream order: the names consecutive from `.000`, the sizes as above, summing to `bytes` |
| `unpacked_bytes` | the sum of the regular files' sizes in the tar: the datadir it restores to (a restorer's disk check reads it) |

**Files.** The parts, `manifest.json`, the statements, `treestate.json`, `SHA256SUMS`, and nothing
else; signatures beside them as in v1. **Never the whole tarball**, so that no reader of v1 or v2 can
half-work on a v3 bundle.

**`SHA256SUMS`.** v1's rule unchanged: every file in the directory except the signatures, sorted
bytewise, so the parts, the manifest, the statements and `treestate.json`. Each part's line equals its
`parts[].sha256`. The whole stream is not listed (it is not a file), and `sha256sum -c SHA256SUMS` works
as before.

**Signature.** As v1: `SHA256SUMS.minisig` signs `SHA256SUMS`. That covers each part by its line, and
the manifest by its line: through the manifest, the part list, `part_bytes`, `unpacked_bytes`, the
whole stream's `sha256` and `bytes`, and `tree_sha256`. Nothing new is signed.

**No object over 49 GiB.** No file of a bundle directory may exceed 49 GiB (52,613,349,376 bytes) in
any format, and none may exceed `part_bytes` in v3. `verify.py` and `mainnet/publish-s3.sh` both refuse
one, so the CDN limit is a checked rule.

**Where it is published.** As v2 (`<base>/main/<H>/`, `<base>/main-insight/<H>/`, each with
`latest/manifest.json`). The fast testnet's bundles use the same rule with their network's name
(`<base>/testnet-yb-fast/<H>/`, `<base>/testnet-yb-fast-insight/<H>/`): `network` is
`testnet-yb-fast`, `profile` is `fast`, the entries sit under `testnet-yb-fast/`, and `pins` names every
ycash6 pin of that network at or below H (`verify.py` `FAST_PINS`: the genesis, the profile's
checkpoints and the prefix's last block, 510,247). Part names are relative to `<base>/<root>/<H>/` and never resolved against
`latest/`: a reader takes `height` from `latest/manifest.json` and fetches everything from `<H>/`.
`publish-s3.sh` uploads the parts first, in order, each with its SHA-256 in the object metadata, checks
every part's size and hash by `head-object`, and only then uploads `manifest.json` and `SHA256SUMS`, so
a reader that sees a manifest sees every part it names, as signed.

**Restoring.** `ycash-bootstrap --network main --source <base>/main/latest/` (ycash6
`contrib/bootstrap`): it checks the signature, the manifest and the pins, then fetches each part,
checks its size and hash before any byte of it is extracted, streams the parts into one extraction
in a staging directory, checks the whole stream's hash and the tree hash at its end, installs, and has
the node check the statement at H. By hand: download the parts, `sha256sum -c SHA256SUMS`, then
`cat <the parts in order> | tar -xzf - -C <datadir> --strip-components=1` (the bundle plus the
datadir on disk).

## Compatibility

`format` is the version field and readers dispatch on it. A reader that does not know v3 refuses it by
its format (`verify.py`: "manifest: format 'ycash-state/3', expected one of ..."; an older
`ycash-bootstrap` refuses any format but v1); a v1 or v2 recipe that fetches `<tarball>` gets a 404,
because v3 never publishes that object. New readers read v1, v2 and the kogany formats as before; a v2
bundle is one part named `tarball`. Published v2 bundles stay valid; the parts of a v2 tarball cut at
1 GiB would form the same stream with the same `sha256` (with a new `SHA256SUMS` and signature).

---

# State bundle with the Yugen proof store, format v4 (`ycash-state/4`)

## In plain words

On a network with Yugen blocks (the fast testnet from its Yugen activation), each Yugen bundle
transaction commits to two proofs by their hashes, and the proofs themselves travel beside the block as
**sidecar** data. They are not in the block files: ycashd keeps them in its proof store,
`<network>/yugen/proofs/`. A v3 bundle copies the block files and the chain state but not that store.
A node restored from one runs at the bundle's height, but it cannot connect its Yugen blocks again from
its own files (`-reindex`, found building a fast-testnet snapshot on 2026-12-05). It also serves those
blocks to peers without their proofs. v4 is v3 plus the proof store. Nothing else changes.

## Contract

Everything in v3's "Contract" applies, except what follows.

**Tarball contents.** v3's entries, plus `<network>/yugen/`, `<network>/yugen/proofs/` and the store's
proof files in it, named `<txid>.bin` (one bundle's two proofs) or `blk-<blockhash>.bin` (one block's
sidecar as received). Both hashes are lowercase 64-digit hex. `yugen/` and `yugen/proofs/` are
directory entries and the proof files regular files; any other type is refused. The proof files are
ordinary members of the tarball: they count in `tree_sha256` (one tree line each) and in
`unpacked_bytes`, and sit in the one bytewise entry order. The two directory entries are written only
together with at least one proof file. Nothing else may sit under `yugen/`:
- `yugen/state.dat` (the Yugen pool state) is never packed. A node without it rebuilds the pool state
  from the bundle's blocks at its first start (ycash6 `src/yugen/state.cpp`, "no state file ... replaying
  blocks"), so the bundle's statement covers what the restored node holds. The pool state is in no
  statement field.
- `yugen/state.dat.stale` and other files are never packed either. The producer leaves out any file in
  the store that is not a proof file.

The proofs are checked against the hashes in the block whenever the node connects a block again, so a
substituted proof file can stop a re-connect but cannot change any verdict.

**When v4 is written.** The capture (`mainnet/supervise.py`) clones `yugen/proofs/` with the bundle's
other directories. The producer (`mainnet/snapshot.py pack`) writes `ycash-state/4` when the capture
holds at least one proof file, and `ycash-state/3` with no `yugen/` entry otherwise (an empty store, or
only `state.dat`). Neither follows a symbolic link: a linked `yugen/` or `yugen/proofs/` is refused. A mainnet bundle without Yugen blocks stays
v3, so older restorers can still read it.

**`manifest.json`.** v3's fields with `format: "ycash-state/4"`. The statement fields are v2's nine.

**Where it is published.** As v3 (`<base>/<network>/<H>/`, `<base>/<network>-insight/<H>/`, each with
`latest/manifest.json`; `mainnet/publish-s3.sh`).

**Restoring.** Only a `ycash-bootstrap` from ycash6 `upgrade/yugen` after beta6 (boyfromcave/ycash6#210)
restores v4. It extracts `yugen/proofs/` with the rest and refuses any other entry under `yugen/`. By
hand: as v3.

## Compatibility

A reader that does not know v4 refuses it by its format. The released beta6 `ycash-bootstrap` refuses
it that way, so a fast-testnet `latest/` that moves to a v4 bundle can be restored only by the
`ycash-bootstrap` from `upgrade/yugen` after beta6 (boyfromcave/ycash6#210). Published v1-v3 bundles stay
valid. A v3 bundle that holds a `yugen/` entry is refused, by `verify.py` and by `ycash-bootstrap`.

The testnet chart's snapshotter (`charts/ycash-testnet/files/snapshot.sh`, `ycash-state/1`, off by
default) packs blocks, chainstate, vaults and yellowback only, and `publish-s3` writes its manifest to
`<network>/latest/`. It must stay **off on a network with Yugen blocks**, for two reasons:
- its bundle would lack the proof store;
- it would overwrite a v4 `latest/manifest.json` with a v1 one.

---

# kogany state cache, format v1 (`kogany-state/1`)

## In plain words

A packed copy of a stopped kogany (Zakura lineage) node's finalized state database at a height, so
the sync gate (plan W1-Y8) or an operator can resume from it instead of syncing from genesis. Zakura's
database has its own on-disk format version, written in the database's `version` file
(`30.2.0` for kogany at `kogany-legacy` = Zakura `2b062412c5`). **A kogany snapshot is valid only for
that state format.** A kogany build whose `DATABASE_FORMAT_VERSION` major differs opens a different
directory (`state/v<major>/`) and ignores the snapshot. A newer minor or patch version may run its
format upgrade on the copy. Restore a snapshot only into a kogany build of the same state format.

## Contract

- **Source.** kogany's `[state] cache_dir`, with koganyd stopped. At a fixed height the producer
  stops it with `[state] debug_stop_at_height = H`, so the finalized tip is exactly `H`. At the
  network tip it is stopped at its tip `H`. The blocks above its finalized tip then sit in the non-finalized
  state, which kogany restores from `non_finalized_state/` on reopen.
- **Tarball** `kogany-main-<H>-state-<state_format>.tar.gz`. Entries sit under
  `state/v<major>/mainnet/` (relative to `cache_dir`). They include every RocksDB file: `*.sst`,
  `*.log` (the write-ahead log, which holds data), `CURRENT`, `IDENTITY`, `MANIFEST-*`, `OPTIONS-*`
  and `version`. They exclude `LOCK`, `LOG` and `LOG.old.*`, the peer cache (`network/`),
  `identity/` and logs.
- **The non-finalized state** (`non_finalized_state/mainnet/`, one file per block above the
  finalized tip) is **required whenever the cache has any**: without it a tip snapshot's state would
  end below its `height`. Its file count is the manifest's `non_finalized_blocks`, and
  `verify.py` checks it against the tarball. A bundle without the field counts as 0. The first four
  bundles (`debug_stop_at_height`, finalized tip exactly at `H`) were packed without the directory
  and have no such field.
- **Encoding.** v1's: bytewise order, fixed headers, `gzip -n -6`.
- **`manifest.json`** (canonical as above):
  - `format: "kogany-state/1"`, `line: "kogany"`, `network: "main"`;
  - `height`, `blockhash` (from the node or the sync gate at `H`), `state_format`;
  - `tarball`, `sha256`, `bytes`, `tree_sha256` (as in v2);
  - `producer`, `version` (the kogany commit or release that wrote it);
  - `non_finalized_blocks`: the number of non-finalized block files included;
  - `agrees_with`: `"ycash6:<sha256 of statement-ycash6.json>"` when the producer checked that the
    `ycash-state/2` statement at the same height names the same block hash; `null` otherwise.
  - At a pinned height, `blockhash` must equal ycash6's pin.
- **`SHA256SUMS`** over the tarball and the manifest.
- **Published** at `<base>/kogany-main/<H>/<file>` and
  `<base>/kogany-main/latest-<state_format>/manifest.json`.
- **Restore**: stop kogany, then
  `tar -xzf <tarball> -C <cache_dir> && cat <cache_dir>/state/v*/mainnet/version`, where
  `<cache_dir>` is kogany's `[state] cache_dir`. The version must equal `state_format`.

---

# kogany state cache, format v2 (`kogany-state/2`)

## In plain words

v1, plus the cache's storage mode. A kogany node runs Zakura's **Archive** mode (the default: every
raw transaction kept) or its **Pruned** mode (raw transactions kept only for a window of blocks below
the finalized tip; headers, hashes, transaction locations, the UTXO set, nullifiers, trees, the vault
and YED state stay). A pruned cache is about a third of an archive one on mainnet (raw transactions
are 18.4 of 25.6 GB), and it is all a node that will run pruned needs: kogany's vault and YED rules
read the block in hand and the kept state, never an old body (workspace
`docs/plans/kogany/research/pruning-assessment.md` §3; decisions 4 and 6). A pruned cache cannot seed
an archive node, lightwalletd-dd's backend, `yindex`, or a check that re-reads old blocks.

## Contract

Everything in v1's "Contract" applies, except what follows.

- **`manifest.json`**: `format: "kogany-state/2"`; `non_finalized_blocks` is required; and:

| Field | Value |
|---|---|
| `storage_mode` | `"archive"` or `"pruned"`: the Zakura `[state] storage_mode` the cache was written (or pruned) under |
| `lowest_retained_height` | archive: `null`. pruned: the lowest height at and above which every raw transaction is in the bundle (Zakura's `lowest_retained_height`, what `getblockchaininfo.pruneheight` reports; `0` while a pruned node has deleted nothing yet). Below it only genesis keeps its body |

  A pruned bundle keeps at least Zakura's Mainnet floor: `lowest_retained_height` is 0, or the
  finalized tip (`height − non_finalized_blocks`) minus `lowest_retained_height`, plus one, is at
  least 10,000 (`MIN_PRUNING_RETENTION`). The infrastructure's pruned bundles use a retention of
  34,560 blocks (30 days at 75 s; decision 8).
- **Producing a pruned bundle.** Prune a *copy* of a stopped archive cache in place with
  `zakura-prune-state --cache-dir <copy> --network mainnet --tx-retention <N> --confirm` (the same
  binary's state format; it deletes the raw transactions below the window with one range tombstone,
  writes the one-way pruning marker and compacts the range), then pack it with
  `snapshot.py kogany --storage-mode pruned --lowest-retained-height <the summary's new lowest
  retained height>`. A node already running pruned is packed the same way with its `pruneheight`.
  The producer states both fields; `snapshot.py` reads no RocksDB.
- **Tarball** `kogany-main-<H>-state-<state_format>.tar.gz` for an archive bundle,
  `kogany-main-<H>-state-<state_format>-pruned.tar.gz` for a pruned one, so both flavours of one
  height can sit side by side.
- **Published**: archive as v1 (`<base>/kogany-main/<H>/<file>`,
  `<base>/kogany-main/latest-<state_format>/manifest.json`); pruned at
  `<base>/kogany-main-pruned/<H>/<file>` and `<base>/kogany-main-pruned/latest-<state_format>/manifest.json`
  (`mainnet/publish-s3.sh`).
- **Restore**: as v1. A **pruned** bundle restores only into a kogany configured
  `[state.storage_mode.pruned] tx_retention = N` with `N` at least 10,000 (Zakura refuses to open a
  pruned database in Archive mode, `zakura-state` `finalized_state.rs`, and refuses a retention under
  its floor at start); the change is one-way, so an archive node needs an archive bundle or a resync.
  An archive bundle restores into either mode (a pruned node prunes it as it commits).
- **v1 bundles** stay valid: `kogany-state/1` bundles were all written by archive nodes and carry
  neither field (`verify.py` refuses a v1 manifest that carries one).
- **The fast testnet.** `network` may also be `testnet-yb-fast`, kogany's network `"Testnet"` (its
  README, "Ports"). Zakura keeps that network's files under `state/v<major>/testnet/` and
  `non_finalized_state/testnet/`, so the entries sit there instead of under `mainnet/`; the tarball is
  `kogany-testnet-yb-fast-<H>-state-<state_format>.tar.gz`, published at
  `<base>/kogany-testnet-yb-fast/<H>/` and `<base>/kogany-testnet-yb-fast/latest-<state_format>/manifest.json`.
  Everything else is as above.
