# Mainnet snapshots (`ycash-state/3`, `ycash-state/4`, `ycash-state/2`, `kogany-state/1`, `kogany-state/2`)

## In plain words

A Ycash mainnet node takes many hours to sync from scratch. These tools pause a node that is already
syncing for a few seconds at a list of agreed blocks, copy its files at each one, and pack every copy
into a checked bundle. The bundles have three uses:
- an operator can start a node in minutes instead of hours;
- the practice networks that copy mainnet's history (testnet-yb-slow and testnet-legacy, the "shadow
  fork") have a ready source at the split block;
- the new Rust node (kogany) can be compared with the current node at the same blocks.

Nothing here changes the node. It uses `-stopatheight`, the `stop` RPC and the read RPCs.

| What | Where |
|---|---|
| The format | [../FORMAT.md](../FORMAT.md), "format v2", "format v3" (the tarball in parts), "kogany-state/1" and "kogany-state/2" (archive or pruned) |
| Pause the node at each height, clone its files | `supervise.py` |
| Statement, tarball parts, manifest, verify | `snapshot.py` (`all`, or `statement`, `pack`, `finalize`; `kogany`) |
| Check a bundle | `python3 -I ../verify.py --tree DIR` |
| Upload one bundle to S3 | `publish-s3.sh DIR s3://bucket/prefix` |
| The manifests of the snapshots taken so far (no tarballs) | `records/<H>/` (`manifest.json`, `statement-ycash6.json`, `SHA256SUMS`, `capture.json`) |
| Offline tests | `../tests/test_mainnet.py` (`make state-test`) |

## The heights, and why

| Height | Why |
|---|---|
| 570,000 | The Ycash fork block (`UPGRADE_YCASH.hashActivationBlock`, pinned in ycash6 and in kogany's checkpoint list). The last shared Zcash block is 569,999; the state here is the first Ycash state. kogany's checkpoint list (W1-Y4) and the sync gate's activation boundaries (`569,999 / 570,000 / 570,001`) meet here |
| 1,100,006 | Canopy activation (Blossom 1,100,000, Heartwood 1,100,003). kogany's W1-Y4 gate is checkpoint sync from genesis to 1,100,005, and from Heartwood the sync gate compares the ZIP-221 history root. A snapshot just past the three upgrades lets the gate restart at the epoch where the comparison changes |
| 2,275,000 | `nYdfMandateEndHeight`: the end of the Ycash Development Fund's mandatory output. Coinbase rules change here, so a block-by-block comparison of kogany against ycash6 wants a restart point on each side of it |
| 2,800,000 | The chain-supply checkpoint (`nChainSupplyCheckpointHeight`, block pinned, the supply totals compiled in). Its statement's `chainsupply_zat` must equal ycash6's compiled `nChainSupplyCheckpointTotalSupply` (1,656,148,924,247,473) |
| 3,079,999 | **The shadow-fork height H_S (decided by the Yellowback lead architect, 2026-11-02; the manifest's `purpose` still says "proposed" because it was written at capture time and is covered by the recorded sums).** The shadow-fork plan's rule: the last copied block is k × 10,000 − 1, at least 1,000 blocks below the tip when the harvest runs; the network tip was 3,087,068 on 2026-11-02. A state bundle here is the starting state of testnet-yb-slow and testnet-legacy, and it is where `mainnet-prefix-v1` ends. If the lead architect picks another H_S, the tip snapshot or a new capture serves instead |
| the tip | For operators: the newest state, taken once the node is synced (the `stop` RPC at the tip; the height is whatever the tip was) |

H_B for testnet bundles follows FORMAT v1's 1,440-block rule. Mainnet heights are chosen, not
periodic: every snapshot here is either an epoch boundary another tool compares at, or the tip.

## The procedure (what was run)

1. **Supervise** the node that is already syncing. The supervisor adopts it: a clean `stop`, then a
   restart with the same datadir and flags plus `-stopatheight=<next height>`.

   ```bash
   nohup python3 -I supervise.py --datadir $WS/wt/.data/ycash-mainnet --bin $WS/wt/.bin/ycash6-65cb4ae0f \
     --snapdir $WS/wt/.snapshots/ycash-mainnet --heights 570000,1100006,2275000,2800000,3079999 \
     --tip --tip-settle 1800 --node-arg=-optimize-getheaders=0 >> supervise.log 2>&1 &
   ```

   At each height the node stops by itself with its chain state exactly at H; `-stopatheight`
   connects nothing above it. The supervisor then clones `blocks/`, `chainstate/`, `vaults/` (and
   `yellowback/` when present) into `<snapdir>/<H>/datadir/main/` with `cp -c`, an APFS
   copy-on-write clone: seconds, and almost no disk, because the clone shares every extent with the
   live datadir until the node rewrites a file. Then it restarts the node towards the next height.
   The pause is the shutdown plus the clone plus the restart, recorded in `<H>/capture.json`. After
   the last fixed height the node syncs to the tip; once it has reported itself synced for 30
   minutes it is stopped, cloned into `tip-<height>/` and started a final time without
   `-stopatheight`.

   `-optimize-getheaders=0`: the datadir had been through a disk-full crash and a `-reindex`, and
   kept a stale header chain. With the default optimisation, ycashd stops asking a peer for headers
   when the last header of a full batch is already known. Its best header was stuck below its own
   tip, so it asked from there, got 160 headers it already knew, and stopped: block download stalled
   at 345,319. The flag is the node's own documented escape hatch (`src/main.cpp`, "Allow disabling
   optimization"); it changes no rule.
2. **Bundle** each capture, while the node syncs on:

   ```bash
   python3 -I snapshot.py all --capture <snapdir>/<H> --bin $WS/wt/.bin/ycash6-65cb4ae0f [--purpose "..."]
   ```

   - `statement`: a second clone, started offline (port 18252, no peers). Any block above H is rolled
     back with `invalidateblock` on that throwaway copy only. The step reads the hash, chainwork,
     `gettxoutsetinfo`, `vault_getinfo`, `yed_getstatehash`, the Sapling root and the chain supply at
     H, checks every compiled pin at or below H, and writes `z_gettreestate H`.
   - `pack`: the tarball from the untouched clone, cut into parts of 1 GiB as it is written
     (`<tarball>.000`, `.001`, ...; `--part-bytes` for another size), and its tree hash. From beta3
     the producer writes only `ycash-state/3` (`ycash-state/4` when the capture holds a Yugen proof store,
     `<network>/yugen/proofs/`, which goes in with it; `yugen/state.dat` never does), a bundle of one part included; the parts joined in
     order are byte for byte the one-file `ycash-state/2` tarball of the same clone.
   - `finalize`: `manifest.json` (with `parts`, `part_bytes`, `unpacked_bytes`) and `SHA256SUMS`.
   - Then `verify.py --tree`.
3. **Record** `manifest.json`, `statement-ycash6.json`, `SHA256SUMS` and `capture.json` under
   `records/<H>/`. Never the tarball.
4. **Disk.** The clones cost little; the parts cost about the datadir's size at H, as one tarball did
   (no whole tarball is ever written beside them). Keep at least 40 GB free. Once a bundle is
   verified and recorded, its parts may be deleted locally: the clone stays, and it reproduces them
   byte for byte (`snapshot.py pack`, same tools), which the recorded `sha256` then confirms.

### `full-insight`: explorers and light-wallet backends

An explorer (Inzyght), lightwalletd-dd's backend and `yindex`'s parity checks need a node with
the address, spent and transaction indexes: `experimentalfeatures=1`, `insightexplorer=1`,
`txindex=1`, the set the ycashd image turns on by default (`YCASHD_INSIGHT=1`). Those indexes are
built from block 0, so turning them on costs a full `-reindex` even on a synced node. A `full-insight`
bundle carries them (`blocks/insight-index/`, and the transaction index inside `blocks/index/`).

The producer is a node that ran with those three flags from its first block or its last `-reindex`.
The flavour comes from the capture: `snapshot.py` packs `full-insight` when the clone holds
`blocks/insight-index/`, and refuses `--flavour full` on such a capture, because its `blocks/index/`
still records `txindex` and `insightexplorer` and a node restored from it without those flags refuses
to start. For `full-insight` the offline statement node runs with the same three flags, and
`statement` also checks that the indexes answer at H (the newest coinbase paying a transparent address,
through `getrawtransaction`, `getaddressdeltas` and `getaddressfirstlastheight`), recorded under
`insight_check` in `meta.json`. The statement and manifest fields are unchanged.

```bash
# the tip of an indexed node: adopt it, wait until it has been synced for 30 minutes, stop, clone, restart
nohup python3 -I supervise.py --datadir <its datadir> --bin <its bin dir> \
  --snapdir $WS/wt/.snapshots/ycash-mainnet-insight --heights "" --tip --tip-settle 1800 >> supervise.log 2>&1 &
python3 -I snapshot.py all --capture $WS/wt/.snapshots/ycash-mainnet-insight/tip-<H> --bin <its bin dir> \
  --flavour full-insight
```

**Restoring** (the same as `full`, plus the three flags):

```bash
# from <base>/main-insight/<H>/ (the height main-insight/latest names), as for full below
printf 'experimentalfeatures=1\ninsightexplorer=1\ntxindex=1\n' >> <datadir>/ycash.conf
ycash-bootstrap --network main --datadir <datadir> --source <base>/main-insight/latest/ \
  --ycashd "$(command -v ycashd)" --cli "$(command -v ycash-cli)"
ycashd -datadir=<datadir>        # no -reindex: it starts at H and syncs the rest from peers
```

What the bundle does not prove: the insight index is covered by the tree hash (the files are the
producer's) but by no statement field (no second implementation computes it). It is not consensus
state: a wrong index shows wrong address history, it cannot make the node accept a block. An
operator who wants it from the blocks alone runs `-reindex` once, which is what the bundle saves.

### kogany

kogany's sync-gate driver (W1-Y8) owns the kogany node; nothing here starts it. For a snapshot at H
the driver runs kogany with `[state] debug_stop_at_height = H` (Zakura `zakura-state` config). The
finalized state then stops exactly at H and koganyd exits. Then:

```bash
python3 -I snapshot.py kogany --cache $WS/wt/.data/kogany-mainnet/state --height H --blockhash <hash at H> \
  --out <snapdir>/<H>/kogany --version <kogany commit> --ycash-statement <snapdir>/<H>/bundle/statement-ycash6.json
```

`--cache` is kogany's `[state] cache_dir`: the directory holding `state/v30/mainnet` and
`non_finalized_state/mainnet`. In practice, clone it first with `cp -c` (seconds) and pack the
clone, so kogany can resume at once. The bundle records the
state format (`30.2.0`) from the database's `version` file, and is valid only for that format
(FORMAT.md). It also includes the non-finalized blocks whenever there are any (a tip snapshot). The
bundle is `kogany-state/2` and names its storage mode: `--storage-mode archive` (the default) for a
cache written in Archive mode.

**A pruned bundle beside the archive one** (FORMAT.md "kogany-state/2"; workspace pruning
assessment, decisions 6 and 8): clone the stopped cache, prune the clone offline with the same
kogany build's `zakura-prune-state`, and pack it with the lowest retained height the prune printed:

```bash
cp -c -R $WS/wt/.data/kogany-mainnet/state <scratch>/state
zakura-prune-state --cache-dir <scratch>/state --network mainnet --tx-retention 34560 --confirm
python3 -I snapshot.py kogany --cache <scratch>/state --height H --blockhash <hash at H> \
  --out <snapdir>/<H>/kogany-pruned --version <kogany commit> \
  --storage-mode pruned --lowest-retained-height <the summary's "new lowest retained height">
```

Restore a pruned bundle only into a kogany configured `[state.storage_mode.pruned] tx_retention = N`
(N at least 10,000): Zakura refuses to open it in Archive mode.

## Publishing (for the chart's snapshotter and the restore)

`publish-s3.sh DIR s3://<bucket>/<prefix>` uploads one verified bundle:
- `ycash-state/3` (and `/2`): to `<prefix>/main/<H>/`, then `<prefix>/main/latest/manifest.json` when
  H is the newest;
- `ycash-state/3` (and `/2`) `full-insight`: to `<prefix>/main-insight/<H>/` and its own `main-insight/latest/`, so
  `main/latest` never names a datadir that needs the index flags;
- `kogany-state/1` and archive `kogany-state/2`: to `<prefix>/kogany-main/<H>/` and `latest-<state_format>/`;
- pruned `kogany-state/2`: to `<prefix>/kogany-main-pruned/<H>/` and `latest-<state_format>/` there.

This is the layout `charts/ycash-testnet` `snapshot.sh publish-s3` uses, with `main` as the network.
The script refuses to overwrite a published height, uploads a `/3` bundle's parts first in manifest
order and the manifest and `SHA256SUMS` last, and refuses any object over 49 GiB (the CDN serves none
over 50 GB; `verify.py` refuses one too). Each part is uploaded with its SHA-256 in the object's
metadata (`sha256`). A re-run after an interrupted upload skips a part only when `head-object` reports
both its size and that hash (every part but the last has the same size, so size alone would keep a
stale part). After the parts, every one is checked again by `head-object`, and the script stops,
writing neither `manifest.json`, `SHA256SUMS` nor `latest/`, if one is missing or differs.
Credentials come from the caller (the private deployment's role); nothing is uploaded from this
machine.

Before publishing, sign `SHA256SUMS` with the release key (`SHA256SUMS.minisig`, ycash-ops
`sign-release`, plan T-6), as for every bundle. `DRY=1` prints the uploads and makes no call at all
(no existence check, no `head-object`, no read of `latest/`).

## Restoring a node from a mainnet bundle

The low-disk way is `ycash-bootstrap` (ycash6 `contrib/bootstrap`, in the release and the image).
Reading a bundle in parts (`ycash-state/3`) needs a `ycash-bootstrap` that knows the parts, which is
being added to ycash6 for beta3; the one in the beta2 release reads one-file bundles only, so restore
a `/3` bundle with it by hand (below) until then. It
reads `latest/` for the height only, checks the signature (required on mainnet), the manifest, the
pins and every part before a byte of it is extracted, streams the parts into one extraction with one
part (1 GiB) of extra disk, resumes a broken download, and has the node check the statement at H
offline before it finishes:

```bash
ycash-bootstrap --network main --datadir ~/.ycash \
  --source https://<cdn>/<prefix>/main/latest/ --ycashd "$(command -v ycashd)" --cli "$(command -v ycash-cli)"
```

By hand, with the bundle plus the datadir on disk (a `/3` bundle names its parts in the manifest; the
whole tarball is never published):

```bash
B=https://<cdn>/<prefix>/main
H=$(curl -fsS $B/latest/manifest.json | python3 -c 'import json,sys; print(json.load(sys.stdin)["height"])')
curl -fsS --remote-name-all $B/$H/{manifest.json,SHA256SUMS,SHA256SUMS.minisig,treestate.json,statement-ycash6.json}
minisign -Vm SHA256SUMS -p ycash-release.pub      # the release key (this repository's keys/ycash-release.pub)
P=$(python3 -c 'import json; m=json.load(open("manifest.json")); print(" ".join(p["name"] for p in m.get("parts", [{"name": m["tarball"]}])))')
for p in $P; do curl -fL -C - -O $B/$H/$p; done  # -C -: an interrupted part resumes
sha256sum -c SHA256SUMS                           # every file, each part included
python3 -I verify.py --tree .                     # optional: entries, headers, pins, the whole stream, tree hash
ycash-cli stop                                    # if a node runs on the datadir
mkdir -p ~/.ycash && cat $P | tar -xzf - -C ~/.ycash --strip-components=1
ycashd -datadir=$HOME/.ycash                      # with your own ycash.conf
ycash-cli getblockhash <H>                        # must equal the manifest's blockhash
```

- The datadir must be empty of `blocks/` and `chainstate/` before the extract. The bundle carries no
  wallet, no `peers.dat` and no `ycash.conf`.
- The node connects the blocks the bundle holds above H, then syncs on from peers.
- A node that wants to recheck the state rather than trust it starts once with
  `-reindex-chainstate`, which rebuilds the UTXO set from the bundle's blocks: hours, not days, and
  no download.
- For the chart: the init container does the same from `<base>/main/latest/manifest.json`, as for
  the testnets (`ycash-bootstrap`, testnet plan §4.4).

## Taken on 2026-11-02 (ycash6 6.22.0-rc1 at 65cb4ae0f)

All bundles below are `verify.py --tree` ok. Each node pause was the clone (0.1–0.5 s) plus the
node's restart. The tarballs of the checkpoint heights were deleted after recording; each rebuilds
byte for byte from its clone, which was shown for 570,000. The H_S and tip tarballs are kept for
publishing.

| Height | Block | `utxo_hash_serialized` | Tarball bytes | Tarball sha256 |
|---|---|---|---|---|
| 570,000 | `0000014fbc59…50c77ec5` (pin) | `c94ae436…80048406` | 18,938,433,104 | `3ea2693c…976c02e3` |
| 1,100,006 | `00000388cfe0…612205d5` | `228377fa…c9f2ec2c` | 20,591,711,514 | `94af4b3f…5fc35ff4` |
| 2,275,000 | `000006e55442…02c9183c` | `b9f2e313…edbd8367` | 23,358,662,189 | `8258fe3b…7287b690` |
| 2,800,000 | `000003170414…3874facb` (pin; supply = compiled total) | `af80d206…7b24473a` | 24,187,791,474 | `7aa4c0d2…56cf006d` |
| 3,079,999 (proposed H_S) | `000005030be4…d31e4bef` | `58b9a13c…07968509` | 24,453,443,316 | `7f09ffe2…574ee45c` |
| 3,087,294 (tip) | `0000014ff36f…7ac3eeee` | `dcc2265d…1601beff` | 24,444,609,639 | `d7f7ecbf…35228d38` |

The full values are in `records/<H>/`.

kogany 1.7.0+383.g081e264c2 (`kogany-state/1`, Zakura state format 30.2.0):
- The sync-gate driver stopped it with `debug_stop_at_height` at each fixed height, and with the
  `stop` at its tip. Each block equals ycash6's at the same height (`agrees_with` names ycash6's
  statement there).
- The tip's block equals the live ycash6 node's `getblockhash 3087341`; ycash6 has no statement at
  that height.
- Only the H_S and tip tarballs are kept.

| Height | Block | Tarball bytes | Tarball sha256 | Non-finalized blocks |
|---|---|---|---|---|
| 570,000 | `0000014fbc59…50c77ec5` | 18,397,165,478 | `86c48395…50075071` | 0 |
| 1,100,006 | `00000388cfe0…612205d5` | 19,680,987,591 | `c291c43f…e1de90b7` | 0 |
| 2,275,000 | `000006e55442…02c9183c` | 21,241,831,647 | `dc88e245…53528322` | 0 |
| 2,800,000 | `000003170414…3874facb` | 21,885,176,031 | `61b83b72…150e09ae` | 0 |
| 3,079,999 (proposed H_S) | `000005030be4…d31e4bef` | 22,429,729,018 | `e74668ed…325311df` | 0 |
| 3,087,341 (tip) | `0000002ba6d9…338461bf` | 22,206,647,600 | `484ad481…bcd68fad` | 1,001 |

The kogany manifests are in `records/<H>/kogany/` (the tip: `records/kogany-tip-3087341/kogany/`).

The pruned pair at the tip (`kogany-state/2`, 2026-11-02): a clone of the tip cache above, pruned
offline with `zakura-prune-state --tx-retention 34560` (the kogany `kc/pruned` build, the same state
format 30.2.0), then packed. The prune kept raw transactions from 3,051,782 (finalized tip 3,086,341
minus 34,560, plus one) and took the state directory from 24 GB to 6.7 GB in 104 s (a debug build); packing took four
minutes. The clone opened in Pruned mode (offline, no peers) at the tip, `getblockchaininfo`
`"pruned": true`, `"pruneheight": 3051782`, `getblock` below it answered `-32603 Block not available
(pruned data)` at every verbosity and above it the block; the same clone in Archive mode was refused
at start ("this database has been pruned and cannot be opened in archive storage mode").

| Height | Block | Mode | Lowest retained | Tarball bytes | Tarball sha256 | Non-finalized blocks |
|---|---|---|---|---|---|---|
| 3,087,341 (tip) | `0000002ba6d9…338461bf` | archive (`kogany-state/1`) | all | 22,206,647,600 | `484ad481…bcd68fad` | 1,001 |
| 3,087,341 (tip) | `0000002ba6d9…338461bf` | pruned (`kogany-state/2`) | 3,051,782 | 5,429,931,325 | `79035357…01dcdb73` | 1,001 |

Its manifest is in `records/kogany-tip-3087341/kogany-pruned/`.

## Taken on 2026-11-17 (ycash6 6.22.0-beta3 at 8bfd4621e)

The beta3 operators' bundle and the first one in parts (`ycash-state/3`). The supervisor stopped the
node with `-stopatheight=3105000` (pause 0.1 s, `records/3105000/capture.json`); the offline statement
copy had settled at 3,105,027 and rolled back to H with `invalidateblock`. Packed in 471 s, then
`verify.py --tree` ok. Published under `main/3105000/` with `SHA256SUMS.minisig` (the release key);
`main/latest/` names it.

| Height | Block | `utxo_hash_serialized` | Bytes (24 parts of 1 GiB, the last 565,381,900) | Stream sha256 | Unpacked bytes |
|---|---|---|---|---|---|
| 3,105,000 | `00000319150b…63a87409` | `b03141fd…d9079f0d` | 25,261,443,852 | `f3a333b1…dbf3ce6c` | 32,782,977,980 |

Restore checks: by hand from the local parts (`sha256sum -c SHA256SUMS`, every file OK, then
`cat <parts> | tar -xzf -`), and on 2026-11-18 from the public URL `main/latest/` with ycash6
`upgrade/vault`'s `ycash-bootstrap` and the 6.22.0-beta3 `ycashd`: the signature verified, the 24
parts and the tree hash matched the manifest, and the offline node agreed with every statement field
and the 20 pins at 3,105,000.

The full values are in `records/3105000/`. No kogany bundle was taken at this height.

## The fast testnet (`--network testnet-yb-fast`)

The same tools pack the fast testnet (testnet-yb-fast). Two things differ from mainnet: ycashd keeps
the network's files in its own subdirectory (`<datadir>/testnet-yb-fast/`), and Yugen is active there
from block 513,488, so the offline statement node, like every fastnet ycashd, needs System B's verifier
(ycash6 `src/init.cpp`: it refuses to start without `-yugenb2verify` and `-yugenbplan` on a network
with a Yugen height). The manifest says `network: "testnet-yb-fast"`, `profile: "fast"`, and its `pins`
are the fast network's (`verify.py` `FAST_PINS`).

Why the fast testnet gets indexed snapshots: a ycashd that syncs it from genesis checks every Yugen
bundle's System B proof again (ycash6 v6.24.0-beta6 `src/main.cpp` `ConnectBlock` calls
`yugen::ConnectBlock` whatever `fExpensiveChecks` says, and `src/yugen/state.cpp` `ConnectBlock`
applies the block with `verify` set), and an explorer's indexes cost a `-reindex` on top. A restored
node starts at the snapshot's block. It rebuilds its Yugen pool state (`yugen/`, not in the bundle)
from the bundle's blocks at the first start, without verifying the proofs again (`Ensure` replays
with `verify` off).

```bash
# ycashd: a copy of a synced fastnet datadir (block files only, then -reindex with the indexes on),
# stopped at H with -stopatheight=H; the capture holds datadir/testnet-yb-fast/{blocks,chainstate,vaults}
python3 -I snapshot.py all --network testnet-yb-fast --capture <snapdir>/tip-<H> --bin <beta6 bin dir> \
  --flavour full-insight --rpcport 18886 \
  --node-arg=-yugenb2verify=<b2verify> --node-arg=-yugenbplan=<yugen-bplan-v1 dir>
# kogany: its network "Testnet" keeps state/v<major>/testnet and non_finalized_state/testnet
python3 -I snapshot.py kogany --network testnet-yb-fast --cache <stopped cache clone> --height H \
  --blockhash <hash at H> --out <dir> --version <release> --ycash-statement <bundle>/statement-ycash6.json
```

Published by `publish-s3.sh` under `testnet-yb-fast-insight/<H>/` (and `latest/`) and
`kogany-testnet-yb-fast/<H>/` (and `latest-<state_format>/`). Signing: the bundle's small files
(`manifest.json`, `SHA256SUMS`, the statement, `treestate.json`) are attached to a ycash-infra
pre-release `state-<root>-<H>`, ycash-ops `sign-release` signs its `SHA256SUMS` there, and the
`SHA256SUMS.minisig` it uploads is copied into the bundle directory before `publish-s3.sh` runs.

Restore (ycashd), with ycash6 v6.24.0-beta6's `ycash-bootstrap`: write `ycash.conf` first, because the
node check starts ycashd with it:

```bash
printf 'testnet=1\ntestnetprofile=fast\nexperimentalfeatures=1\ninsightexplorer=1\ntxindex=1\nyugenb2verify=<b2verify>\nyugenbplan=<plan dir>\n' >> <datadir>/ycash.conf
ycash-bootstrap --network testnet-yb-fast --datadir <datadir> --state \
  --source https://snapshots.ycash.team/testnet-yb-fast-insight/latest/ --ycashd "$(command -v ycashd)" --cli "$(command -v ycash-cli)"
```
