# ycash-infra — the Ycash light-wallet backend on Kubernetes

The deployment of a scalable, non-custodial light-wallet backend for Ycash and Ycash Yellowback
(YED) on the vault network upgrade: a pool of `ycashd` full nodes, a horizontally scaled
`lightwalletd-dd`, an address index (`yindex`) that keeps per-user polling off the node, a Redis
verdict cache, and an Envoy Gateway in front that terminates TLS and transcodes gRPC-web for the
browser wallet (`yew/web`). One Helm chart, two value sets: **`kind`** (one laptop, regtest,
miner in-cluster) and **`eks`** (AWS). Nothing in this repo is cloud-specific; the EKS values
swap storage class, load balancer, DNS and secrets and nothing else.

Design and decisions: [docs/plans/ycash-infra-plan.md](docs/plans/ycash-infra-plan.md)
(ideation record: workspace `docs/ideation/yellowback-web-wallet-and-k8s-plan.md`, branch
`ideation/web-wallet`). Working rules: [AGENTS.md](AGENTS.md). Part of
[Ycash vaults and Yellowback](https://github.com/boyfromcave/yellowback).

## In plain words

This repository holds the recipes for running Ycash's public services: the light-wallet backend
(the servers a phone or browser wallet talks to), the three Ycash **testnets** that rehearse the
Ycash Yellowback (YED) vault upgrade, and the build of the Ycash node's container image. Everything
here is generic: no account, domain or key that identifies an operator is in it. An operator's own
settings live in a separate, private deployment repository that uses these recipes.

| What | Where | For whom |
|---|---|---|
| The Ycash node container image, `ghcr.io/boyfromcave/ycashd` | [images/ycashd/README.md](images/ycashd/README.md) (what it is, how to run and verify it), built by `node-image` | anyone running a testnet node |
| The three testnets: testnet-yb-fast, testnet-yb-slow, testnet-legacy | [The testnets](#the-testnets) below | testers, operators |
| The light-wallet backend on Kubernetes (kind on a laptop, EKS on AWS) | [Quick start (kind)](#quick-start-kind), [Promotion to AWS (EKS)](#promotion-to-aws-eks) | developers, operators |
| Published bundles: the Zcash testnet history (`testnet-prefix-v1`) and the Zcash parameters (`zcash-params-v1`) | [Releases](https://github.com/boyfromcave/ycash-infra/releases), `bundles/` | node operators |
| The Ycash release key, the public key that signs release checksums | [keys/README.md](keys/README.md) | anyone verifying a download |

## The testnets

Three practice networks with worthless coins, all built from Zcash's testnet history up to block
510,247 (harvested and published reproducibly by `testnet-prefix.yml`) and split at block 510,248,
where Ycash itself forked:

| Testnet | Rehearses | Node flag | P2P / RPC ports |
|---|---|---|---|
| testnet-yb-fast | Yellowback with its waiting periods shortened (set and bond maturity 48 blocks) | `-testnet -testnetprofile=fast` | 18833 / 18832 |
| testnet-yb-slow | Yellowback with mainnet's values; the activation itself is rehearsed live | `-testnet -testnetprofile=slow` | 18933 / 18932 |
| testnet-legacy | today's Ycash rules, no upgrade: the control network | `-testnet -testnetprofile=legacy` | 19033 / 19032 |

- **Seed nodes** (always on, fixed addresses): `infra/testnet-seeds`, Terraform for EC2 + Elastic
  IPs. Each host serves all three networks; deploy, upgrade, reset and status per network.
  The public names, one per network, each with an A record for every seed host:

  | Network | Name | Check |
  |---|---|---|
  | testnet-yb-fast | `fastnet-seed.ycash.team` | `nc -vz fastnet-seed.ycash.team 18833` |
  | testnet-yb-slow | `slownet-seed.ycash.team` | `nc -vz slownet-seed.ycash.team 18933` |
  | testnet-legacy | `legacy-seed.ycash.team` | `nc -vz legacy-seed.ycash.team 19033` |

  A connection means that network's P2P port is open. RPC stays on `127.0.0.1` (the port one below) and is not part of this check. A name with two addresses answers for one of them per `nc`; both records are in DNS.
- **Services** (light-wallet backend per network, on demand): `infra/eks/module` plus
  `charts/ycash-lightwallet` and `charts/ycash-testnet`, one namespace per network. The testnet chart
  also carries, per network and behind values flags, the **faucet** (`images/faucet`, testnet mode;
  needs the Yellowback lead architect's T-9), the **probe and status page** (`images/testnet-status`), the **snapshotter
  and bundle verifier** (state bundles, `bundles/state/FORMAT.md`) and the **alerts**
  (kube-prometheus-stack): [charts/ycash-testnet/README.md](charts/ycash-testnet/README.md#the-services).
- **Miners** (block production): GPU miners rented by the hour on Vast.ai, mining Equihash 192,7
  through yolo pools; the image is `images/miner` (no miner binary: it downloads lolMiner at start and checks its pinned SHA-256) and
  `scripts/vast-fleet.py` keeps the fleet at the size a private fleet file asks for, each miner
  paid at its own address from the file's `payouts` (transparent, Sapling or post-quantum):
  [infra/vast-miners/README.md](infra/vast-miners/README.md). No node mines with `-gen` on AWS.
- **Block explorer** (local stack first, then the `fastnet-explorer.ycash.team` host): `explorer/`,
  a Compose stack of ycashd with the explorer indexes and ZMQ, PostgreSQL, the Inzyght explorer
  (unmodified, built locally: it has no licence file yet) and a proxy that switches to automatic
  HTTPS with one variable. `make explorer-up`: [explorer/README.md](explorer/README.md); plan:
  workspace `docs/plans/explorer/explorer-plan.md`.
- **Light-wallet server for the fast testnet** (`fastnet-lightwallet.ycash.team`, for beta3): a
  seeds-module host with its own node (insight indexes), `lightwalletd-dd`, a gRPC-web proxy and a
  TLS proxy on port 443, serving the mobile app (native gRPC) and the web wallet (gRPC-web) at one
  name: [infra/testnet-seeds/README.md](infra/testnet-seeds/README.md#the-lightwallet-a-networks-lightwallet).
- **The plan:** workspace `docs/plans/yellowback-testnet-plan.md`.

## Node line: `upgrade/vault`, post-quantum

The `ycashd` image is built from the workspace's `ycash6` tree as checked out, which is
`upgrade/vault` (`make images`; `YCASH6=` points elsewhere). The post-quantum line
(`upgrade/quantum-vaults`) has been merged into `upgrade/vault`, so those nodes answer
`yed_getinfo` with `rpcversion` 9 (beta2: the scheme-visible post-quantum addresses), 10
(beta3) or 11 (beta4: the v2 coinbase price tag with a post-quantum payout key), and
`lightwalletd-dd` built from the same `upgrade/vault` accepts it (`MinRPCVersion..KnownRPCVersion`:
9..11 from beta4, 9..10 in beta3, exactly 9 before). The chart's arming Job accepts a node whose
`rpcversion` is in `ycashd.rpcVersion..ycashd.rpcVersionMax`, by default 9..15, so no `--set` is
needed for these trees. For a lightwalletd-dd from before beta4 set `ycashd.rpcVersionMax=10`
(before beta3, `9`; an `upgrade/vault` one from beta4, `11`); for an older line, both values to the
number `make line` prints.

**PQREADY (`upgrade/pqready`, ycashd 6.25.0, `rpcversion` 14).** The upgrades are now ordered
PQREADY → Vault → Yugen. PQREADY (branch ID `50515231`) sits directly before Vault and carries the
post-quantum signature schemes and addresses and a two-step coinbase rule: from step 1 a mature
coinbase paid to a post-quantum address is spent without shielding; from step 2 every coinbase
output of value pays a post-quantum address, and no coinbase must be shielded any more. Nothing in
this repository decides those rules: `yindex` and the probes read what the node answers.
`getblocktemplate` carries `pqcoinbase` (`step`, `step1height`, `step2height`) on a network with a
step 1 height. On regtest a Vault height with no PQREADY height implies PQREADY at the same height
(ycashd and koganyd alike), so the kind overlay's `-nuparams` and `kogany.activationHeights` need no
change; the kogany configmap renders a `PQReady` height when one is given. From step 2 a node whose
`-mineraddress` is not post-quantum refuses to start, and a node with a wallet and no
`-mineraddress` mines to a post-quantum address of its own; regtest has no step 2 unless
`-pqcoinbaseonlyheight` is set. `LINE=pqready` selects `upgrade/pqready`, but **it does not pass
`make line` yet**: `make line` (below) requires the ycashd trees to speak one rpcversion, and on
`upgrade/pqready` ycash6 reports 14 while ycash-dd still reports 11, so every image target stops at
`rpcversion differs between the node trees: 14 11`. It works once ycash-dd's `upgrade/pqready`
reports 14. The kind-on-kogany overlay gives koganyd the rig's Falcon height
(`activation_heights.pq_falcon_height = 0`, ycashd's `-pqfalcon=1`), so both nodes judge a coinbase
paying an FN-DSA-512 script alike.
`yindex` indexes the
post-quantum address forms (below), and the regtest arming Job creates the attestor set at the
YED module's `BOND_MATURITY` (8 on regtest), above the post-quantum line's floor of 2.

**No smoke test** has yet been recorded running this chart against post-quantum nodes.

## What runs, and what is shared

Nothing is shared between replicas at any tier. The chain itself is the replicated state and the
Ycash protocol replicates it; Kubernetes only load-balances.

| Tier | Replicas | Owns | Why more than one |
|---|---|---|---|
| Envoy Gateway | 2+ | nothing | TLS, gRPC-web, rate limits, HA |
| `yindex` | 2+ (stateless) + 1 Postgres | the address → UTXO/txid index, written by one ingester | takes `GetAddressUtxos`/`GetTaddressTxids`/`GetTaddressBalance` off the node entirely |
| `lightwalletd-dd` | 3–50, HPA | its own compact-block cache (≈106 MB for all of Ycash, rebuilt in minutes) | client fan-out |
| Redis | 1 (+replica on EKS) | the tip-hash-keyed cache of `yed_*` verdicts | per-user polling becomes per-block work |
| `ycashd` | 2–5, StatefulSet, one PVC each | its own full copy of the chain, synced from the Ycash P2P network like any node | RPC read capacity, rolling restarts |

A `ycashd` cannot share a datadir (it locks it; LevelDB has one writer). The StatefulSet gives
each node a stable name and its own disk; a ClusterIP Service round-robins JSON-RPC across the
nodes whose readiness probe (synced, within one block of the best tip) passes. Any node relays a
transaction. Two nodes can disagree at the tip for a block during a reorg; the light clients'
10-block rewind already covers that and the kind suite exercises it.

Envoy routes by gRPC method: the three address methods of `CompactTxStreamer` go to `yindex`,
everything else to `lightwalletd-dd`. **No source change in `lightwalletd-dd`** and no new RPC
surface: clients still see exactly the four services of the proto
(`CompactTxStreamer`, `YellowbackStreamer`, and nothing else).

`yindex` takes every transparent address form the post-quantum node line renders or accepts:
`s1…`/`sm…` P2PKH and P2SH, YED `yb…`/`yt…`/`yr…` (35 characters, mapped to the transparent
twin), plain-YEC post-quantum `sqf…`/`sqs…`, `tqf…`/`tqs…`, `rqf…`/`rqs…` (53 characters: a
`TX_PQPKH` output, `20 <SHA256(scheme‖pk)> 51|52 c2`, D-Q-20) and post-quantum YED
`ybf…`/`ybs…`, `ytf…`/`yts…`, `yrf…`/`yrs…` (53 characters, mapped to the plain form of the same
network, scheme and key hash). Since decision D-9 a post-quantum address is
Base58Check(3-byte version ‖ keyHash), the version naming network, coin and scheme (`f` FN-DSA-512,
`s` SLH-DSA-SHA2-128s); the pre-D-9 form (2-byte version ‖ scheme byte) is refused, a clean cut,
and `yindex/internal/addr` checks every row of the node lines' shared vectors file. The old mainnet
YED prefix `ye…` is refused, as the post-quantum node refuses it (D-Q-21).

**Bonsai and Falcon multisig addresses (beta7, node `rpcversion` 15).** `yindex` also takes the two plain-YEC
forms `sqb…`/`tqb…`/`rqb…` (Bonsai, `20 <key hash> 53 c2`) and `sqk…`/`tqk…`/`rqk…` (multisig,
`20 <policy hash> 52 c3`). Neither can hold YED; `ybb…`, `ybk…` and their test forms are refused. It never
answers "no coins" for one it did not look up:
- The index finds these outputs by their script, so they are kept even while the node is older than beta7 and
  prints no address for them.
- Before it answers, `yindex serve` asks its node with `validateaddress` whether the network has the form (Bonsai
  needs a height). One answer per address version is kept for a minute, so a long list costs at most six calls. If
  the node says no, the request fails with `InvalidArgument`; if it does not answer, with `Unavailable`.
- **Upgrade all nodes first.** While beta6 and beta7 nodes stand behind one Service, the answer depends on which one
  is asked: a beta6 node does not know the forms, and they are refused for up to a minute at a time. Bring every
  node to beta7 before wallets use the two forms. The older address forms are not affected.
- **First start after the upgrade:** the new column and its index hold the `blocks` table, so address questions wait
  that long, once. Measured with 3.1 million rows (mainnet's size) on Postgres 17 in a container on a busy laptop:
  1.5 to 3.9 seconds. It was not measured on RDS.
- **Migration:** blocks an older `yindex` stored are read again in the background, lowest first
  (`blocks.pqforms`). New blocks go first: the reading works for one second at a time, then rests in proportion to
  the time that took, so an idle node serves more blocks and a busy one fewer (`yindex.reread.dutyPercent`, default
  75, and `yindex.reread.fetches`, blocks asked at once, default 4). Progress: the metric
  `yindex_reread_blocks_left` (0 = done) and a log line every 10,000 blocks. Until the last one is done the two forms
  fail with `Unavailable`; every other address is answered throughout. Nothing is run by hand, and after a rollback
  to an older image the blocks it wrote are read again the same way.

**An index that is behind refuses.** While the index is more than `yindex.maxLagBlocks` (default 8) behind the node,
every address question, of every address form, fails with `Unavailable` and a text that names both heights: a fresh
database or a restored backup would otherwise answer 0, or show spent coins as unspent. Eight blocks are ten
minutes; a new block (1 behind, for at most one 2-second poll), a reorganisation of up to 7 blocks and a slow poll
stay below it. When the node is away `yindex` goes on with the last height it saw, for 5 minutes
after the node's last answer (a restart stays below; a chain without new blocks does not count, only a node that
does not answer); then, and in a pod that never saw a height, it refuses everything. A `GetTaddressTxids` with
an end past the node's height, however large, means "up to the newest block" and follows the same rule. YEW (web and
mobile) stops the sync at this error, keeps the balance it had and shows the text; `yewd` reads its node and does not use `yindex`.

**An answer says how far the index was.** Every address answer carries the gRPC trailer `address-index-height`: the
block the index had read when it answered (lightwalletd-dd sends the same trailer, with its own tip). Blocks mined
while the index is behind are missing from a history without an error; YEW counts only blocks up to that height as
read and reads the rest at a later sync, plus its last 10 blocks again for reorganisations. A client that does not
know the trailer ignores it. It needs no change in the gateway: over gRPC-web it travels in the body.

- Deploy this image before the YEW release that uses it. With an older image that YEW reads its last 40 blocks again
  at every sync, enough for 8 blocks of lag and 5 minutes of silence at the defaults; do not raise
  `yindex.maxLagBlocks` while older images or older YEW builds are in use.
- A YEW without this change reads only its last 10 blocks again: it misses history if the index is 11 or more blocks
  behind, and it may be 8 behind already when the node falls silent. Its balances recover by themselves.

`/ready` means: Postgres answers and this pod has seen the node's height. "Behind" and "the node went
away" are not part of it. All pods read the one index and ask the one node Service, so all would leave the Service
together (with one replica: the only one), and wallets would get the gateway's bare error in place of the text. Alert
on the metrics instead, and on missing ones too: a pod whose node does not answer leaves `yindex_node_height` and `yindex_lag_blocks` out, so an alert on the lag alone stays silent.

```
yindex_lag_blocks > 8                              # for 5m: the index is behind (yindex.maxLagBlocks)
yindex_tip_height unless yindex_node_height        # for 2m: this pod gets no node height; it refuses after 5 minutes
absent(yindex_tip_height)                          # for 5m: no pod reads the index
```

`lightwalletd-dd`'s own taddr methods
accept the same forms when it serves `--yellowback` (`frontend/service.go` `taddrOf`,
`checkTaddress`), but the five address methods stay in `yindex.routes` so that address queries are
answered from the index and never reach the node.

`GetAddressUtxos` sets `coinbase` (`GetAddressUtxosReply` field 7, lightwalletd-dd beta4) as
lightwalletd-dd does: true when the output's transaction is a coinbase, i.e. its one transparent
input has the null prevout (`yindex/internal/txparse`, lightwalletd-dd's `parser.IsCoinbase` line
for line). The ingester stores the flag in `outputs.coinbase`. **Migration (beta4):** an index
written by an older yindex gets the column at the first start of the new image (`schema.sql`, a
guarded `ALTER TABLE`, NULL on the old rows; metadata only, no table rewrite); `yindex ingest`
then backfills those rows from the stored transactions (`txs.raw`, the first 64 bytes) before it
ingests, logging `backfill coinbase: N outputs set`, and `yindex serve` answers any row still NULL
from `txs.raw` itself, so the flag is right whichever pod rolls first. Nothing is run by hand: the
ordinary rollout (`make eks-deploy`, the kind chart upgrade) is the migration. Rolling back to an
older image is safe (it ignores the column); dropping the schema and re-ingesting (EKS runbook §7)
also works and yields the same flags.

## Quick start (kind)

Prerequisites: Docker Desktop, `kind`, `kubectl`, `helm` (`brew install kind kubectl helm`),
`grpcurl` for the smoke test. The node and lightwalletd-dd images are built from the workspace's
main repo dirs `../ycash6`, `../ycash-dd` and `../lightwalletd-dd` (override `YCASH6=`, `YCASH_DD=`,
`LWD=`), on the branch `BRANCH` names (default `upgrade/vault`; `LINE=quantum` is shorthand for
`BRANCH=upgrade/quantum-vaults`, `LINE=vault` for `upgrade/vault`). `make line` checks that each
tree's HEAD contains `BRANCH`, that the ycashd trees speak one rpcversion and that
lightwalletd-dd accepts it (`RPC_VERSION=11` requires that number), and prints it. lightwalletd-dd
accepts the node rpcversions `MinRPCVersion..KnownRPCVersion` (9..11 from beta4, 9..14 in
beta6, 9..15 from beta7), and the chart's arming Job refuses a node whose rpcversion is outside
`ycashd.rpcVersion..ycashd.rpcVersionMax` (default 9..15: `upgrade/vault` trees speak 11 from beta4,
10 in beta3, `upgrade/pqready` trees 14, or 15 from beta7; for an older line set both to `make line`'s number). The node image needs
`contrib/docker/ycashd/` (K0a) in the node tree; the first build is a full `zcutil/build.sh` and
takes 1–2 h on a laptop (depends are cached in a Docker build-cache mount afterwards).

```bash
make images        # ycashd + lightwalletd-dd (from the BRANCH's trees), yindex, web, faucet; again after a chart change that needs it
make demo          # the demo kit: cluster, images, mkcert certificate, Grafana, the chart; prints the URLs (docs/try-it.md)
make kind-up       # cluster + Envoy Gateway + cert-manager + the chart with values-kind.yaml
make kind-smoke    # GetLightdInfo / GetYellowbackInfo / GetVaultInfo / GetChainInfo / ListSets through the gateway over TLS
make kind-parity   # yindex vs lightwalletd's node-proxied answers for every address the chain touched (plan K3)
make kind-load     # ghz against the gateway: the node's RPC ceiling per method (plan K1)
make kind-down
```

A chart change can need rebuilt images (the hardened chart's read-only root filesystem crash-loops a
`web:local` built before its pid file moved to `/tmp`), and kind reuses any `:local` image: every
`make image-*` labels its image with a hash of its Dockerfile and the files it copies in, and
`make kind-load` (so `kind-up` and `demo`) refuses an image whose label differs from the tree, naming
the `make image-…` to run (`make image-check` alone; `ALLOW_STALE_IMAGES=1`, or `=ycashd,web` by name,
to go on). `kind-up` fails unless every Deployment and StatefulSet rolls out (`ROLLOUT_TIMEOUT=10m`
each) and no pod is failing.

The kind overlay runs one regtest `ycashd` with every upgrade through Canopy plus the vault
upgrade active from height 1 (the seven `-nuparams` the devnet uses; the light clients' regtest
parameters assume exactly that chain) and Falcon admitted from it (`-pqfalcon=1`, as on mainnet), a bootstrap Job that mines the chain past coinbase maturity, and a
miner Deployment that keeps mining one block every few seconds, and (`regtest.armYellowback`)
the arming Job: the devnet's `up` recipe for one node — `set_create` the YED attestor set from
the node's wallet (OPEN, 15 seats, maturity = the YED module's `BOND_MATURITY`: 8 on regtest,
48 on testnet-yb-fast, 16,128 on mainnet and testnet-yb-slow — the node refuses a set below its
network's minimum (2 on regtest), D-Q-31, and the module adopts only that value; `regtest.attestorSet.maturity` overrides and the render fails on
either mistake), mine it, record its id in ConfigMap `ycash-yellowback-set` (the StatefulSet's
`YCASHD_YELLOWBACK_ATTESTOR_SET`) and one attestor key in Secret `ycash-yellowback-attestor`,
restart the node, wait for `yed_getinfo` and check its `rpcversion` against `ycashd.rpcVersion..rpcVersionMax`, roll lightwalletd (it probes `yed_getinfo` at startup).
After it, `GetYellowbackInfo` reports `upgrade.status: active` and `attest.status: UNARMED`
(no attestors are registered yet). The Job is idempotent, and
`kubectl -n ycash logs -l app.kubernetes.io/component=arm-yellowback --all-containers` shows what it did.

### YED for real: attestors, prices, pool quotes (K0c)

```bash
make kind-personas-up      # the node as the quoting pool (one helm upgrade), yellowback-quote, 3 attestors, attest/subscribe agents, the price walk
make kind-personas-status  # attest ARMED? the price, the mint gate, a $100 estimate
make kind-personas-down    # stop the agents; the chain stays ARMED
```

`scripts/kind-personas.py` runs the devnet's own agents from the workspace (`ycash6/contrib/yellowback`:
the Rust `yellowback-attest`, built with `cargo build --locked --release` in its crate, and the Python
`yellowback-quote` under the workspace venv) against the node's host port 18832; the chart's miner is
the heartbeat and every block it mines carries the node's quote tag. State, configs, logs and the
attestation bus: `~/.local/state/ycash-infra/personas`. After it `yed_getinfo` is `ARMED` with a
price and `mint_availability` lists classes A, B, C; the web wallet mints, sends and redeems YED
(`yew/web/scripts/test-web-smoke.sh --kind --mint https://localhost/`). The arming sequence, RPC by
RPC: plan §1.2. A `helm upgrade` from a chart without K0c's payout lookup restarts the node without
its pool flag; `make kind-personas-up` again puts it back (it is resumable).

### kogany on kind (the third node line, regtest only)

```bash
make image-koganyd KOGANY=<kogany tree> KOGANY_JOBS=4   # ycash/koganyd:local (koganyd --features "ycash yugen"; ycash alone on a tree without yugen)
make kind-up-kogany     # cluster ycash-kogany + add-ons + the chart with values-kind.yaml + values-kind-kogany.yaml
make kind-down-kogany   # deletes ycash-kogany only
```

`kind-up-kogany` is `kind-up` for `nodeLine: kogany` in a cluster of its own, `KOGANY_CLUSTER`
(default `ycash-kogany`, from `kind/kind-kogany.yaml`: one node and no host ports, so it runs beside
the `ycash` cluster, which holds ports 443, 9067 and 18832). `kind-load-kogany` loads `koganyd:local`
and the images the kogany backend still runs: `ycashd:local` is kogany's test rig (`connect=` kogany,
no listen) and keeps the wallet the miner, the bootstrap and arming Jobs and the faucet use (kogany is
wallet-less); `lightwalletd:local` and `yindex:local` read koganyd's RPC. `scripts/kind-up.sh` takes
the chart's value files as `VALUES="values-kind.yaml values-kind-kogany.yaml"`. With no host ports,
reach it through a port-forward, e.g.
`kubectl --context kind-ycash-kogany -n ycash port-forward svc/ycash-kogany 18832` and a JSON-RPC
`getblockchaininfo` on `127.0.0.1:18832` (no RPC authentication; ClusterIP only).

Two things it needs from the images (found on the first run, 2026-11-02): `ycashd:local` must be
built from ycash6 at or after `2904a2046` (`PROTOCOL_VERSION` 270200). With Vault active from height
1, kogany refuses a peer below Vault's 270200 (as ycash6 does), so an older rig image (270013)
connects, hands over a few blocks and is then dropped at every `version` message: kogany stays at
that height while lightwalletd-dd waits. And yindex's ingest sends `getblockcount` with
`"params": null`, which ycashd accepts and koganyd answers with `-32600 Invalid request` (kogany
RPC gap). From a worktree under `wt/`, pass `WORKSPACE=` the workspace root so the image stamps are
checked against the main trees.

### The demo kit (`make demo`)

`make demo` is the kind cluster as a thing a person tests in a browser: idempotent, it creates
the cluster if needed, loads the images (the wallet bundle is built from the workspace's
`yew/` tree, or `YEW=` a worktree), installs a certificate for `localhost` from
**mkcert**'s local CA as the gateway's TLS Secret (`make kind-cert`; `mkcert -install` puts
that CA into the **system trust store**, a password prompt once; without mkcert the self-signed
certificate stays and Chrome warns), installs kube-prometheus-stack (`MONITORING=1`, the
default for `demo`) with Grafana at `/grafana/` on the gateway and the chart's dashboard
(lightwalletd gRPC rate/latency and the `yed_*` cache, yindex lag, the node RPC probe), and
applies the chart with the **faucet** on: `regtest.faucet.enabled` (regtest only) runs
`images/faucet` — `yew/web/scripts/fund-helper.py`'s logic as a Deployment speaking JSON-RPC to
the RPC Service — behind the gateway at `https://localhost/faucet/` (same origin as the wallet):
a page (paste an address → Send 2 YEC, public or private by prefix; Mine 1 block; the node's
address; the tip), the helper's routes (`/send`, `/fund`, `/fund_t`, `/address`, `/mine`,
`/reorg`), one acting request per 5 s, and the Sapling proving files at `/faucet/params/`
from a PVC an init container fills once (download.z.cash, SHA-256 checked) for the wallet's
Settings source field. The tester's guide, screen by screen: [docs/try-it.md](docs/try-it.md).

### Troubleshooting

- **Every `docker pull` / `kind create` hangs** on macOS in a non-interactive shell: Docker
  Desktop's keychain credential helper is waiting for a GUI prompt. Run with a credential-free
  config that keeps the plugins and contexts: `make docker-noauth` prints the `export` line
  (it writes `~/.docker` minus `credsStore` into a scratch dir and symlinks `cli-plugins`,
  `contexts` and `buildx` into it).
- **`helm upgrade` says another operation is in progress**: a previous `kind-up.sh` (`--wait`)
  is still running or was killed; `helm rollback ycash <last good revision>` or
  `helm uninstall ycash -n ycash` and run `make kind-up` again.
- **Resetting the regtest chain** (after changing `ycashd.extraArgs`): `make kind-reset-chain` deletes
  the node and Postgres volumes, the recorded attestor set and the one-shot Jobs, then re-runs the
  chart; the bootstrap and arming Jobs rebuild everything in a few minutes.
- **`YellowbackStreamer` is "unknown service"**: the node only registers `yed_*` once an
  attestor set exists and lightwalletd probes for it only at startup; check
  the arming Job (`-l app.kubernetes.io/component=arm-yellowback`) finished and roll `deployment/ycash-lightwalletd` if it started before
  the node was armed.
- **`kind load docker-image` fails with `ctr: content digest ... not found`** for a multi-arch
  image pulled with `--platform` (the kubectl image): the kind nodes pull from Docker Hub
  themselves, so leave it to `pullPolicy: IfNotPresent` or `docker exec ycash-worker crictl pull`.
- **`load/run.sh` reports mostly `local_rate_limited` / `ResourceExhausted`**: from one IP the
  gateway's per-IP limit and lightwalletd's Yellowback bucket are the ceiling; see the script's
  header and plan §4.

## Promotion to AWS (EKS)

```bash
cp infra/eks/terraform.tfvars.example infra/eks/terraform.tfvars   # region, domain, hosted zone, ACME email
make eks-up            # terraform: VPC, EKS, IRSA, ECR, RDS, Secrets Manager, the add-ons (one apply)
make eks-push          # the four images to ECR at their revs
make eks-deploy        # the chart with values-eks.yaml; external-dns writes the record, cert-manager issues
make eks-smoke         # scripts/smoke.sh against https://<domain>
make eks-down          # helm uninstall + terraform destroy
```

Step by step, with the cost estimate and the rollback table: [docs/eks-runbook.md](docs/eks-runbook.md).
`make eks-validate` (CI job `eks`) checks all of it offline: `terraform validate` and the EKS
render through kubeconform with the CRD schemas.

`values-eks.yaml` differs from kind in: `gp3` storage class and real PVC sizes; mainnet or testnet
node flags; the Envoy Gateway behind an NLB with a Route53 record and a cert-manager
Let's Encrypt issuer; `rpcuser`/`rpcpassword` and the RDS url from AWS Secrets Manager through External Secrets;
HPA 3–50 on `lightwalletd-dd`; the plaintext listener off; client-supplied forwarding headers
dropped at the edge (plan §5 A-3); kube-prometheus-stack required. The public
`lite.ycash.xyz` endpoint stays where it is (the Yellowback lead architect's decision I-8,
2026-10-08); this chart is for a second endpoint until the Yellowback lead architect says otherwise.

## Layout

```
images/ycashd/        the published ycashd image's page (README); the image is built from the node tree's own contrib/docker/ycashd/Dockerfile
images/yindex/        Dockerfile for yindex
images/web/           Dockerfile + nginx.conf for the yew/web bundle (K4)
images/faucet/        the faucet: regtest (kind demo) and testnet modes, faucet.py (JSON-RPC, the pages, /params/), fetch-params.py (the init container), its README
images/testnet-status/ a testnet's probe (nodes, seeds, state hashes -> /metrics) and public status page, its README
images/inzyght/       the Inzyght block explorer, cloned and built at one commit (local builds only: no licence yet), its entrypoint (config from the environment, schema on first start), its README
images/miner/         the testnet GPU miner launcher: downloads lolMiner (or, once pinned, miniZ) at start, SHA-256 checked, Equihash 192,7 / ZcashPoW; no miner binary in the image
explorer/             the block explorer stack: compose.yaml (node, PostgreSQL, Inzyght, Caddy), the host-node override, .env.example, its README
yindex/               Go: the address index (ingester, Postgres store, gRPC server for the three address methods)
charts/ycash-lightwallet/   the chart; values.yaml (defaults), values-kind.yaml, values-eks.yaml, values-testnet.yaml (over values-eks.yaml), values-{yb-fast,yb-slow,legacy}.yaml (one release per testnet); gateway.extraListeners puts the testnet faucet and status hosts on its gateway
charts/ycash-testnet/       the testnets' network roles: ycash6 seeds, the ycash-dd verifier, the prefix restore, and per network the faucet, probe, status page, snapshotter and alerts (flags); values-{yb-fast,yb-slow,legacy}.yaml; not yet run on a cluster (its README)
kind/kind.yaml        the kind cluster (ports 443 and 9067 mapped to the host); kind/kind-kogany.yaml the kogany backend's (one node, no host ports)
scripts/              kind-up.sh, demo.sh + kind-cert.sh (the demo kit), smoke.sh, parity.sh (K3), kind-personas.py (K0c), wait-for.sh, vast-fleet.py (the Vast.ai miner fleet; tests/ with a stand-in Vast API)
load/                 ghz scenarios (plan K1)
infra/eks/            Terraform: module/ (VPC, EKS, node group, IRSA, ECR, RDS, Secrets Manager, the add-ons as helm_release; one namespace per network) and a thin example root
infra/testnet-seeds/  Terraform: the seed hosts on EC2 + Elastic IPs (ips/, nodes/), every testnet on each host, seedctl; the same module makes the pool, explorer, lightwallet and x402 hosts (its README)
infra/mainnet-harvest/ Terraform: the mainnet history harvest on a one-shot EC2 instance (results bucket, launch template; its README)
infra/vast-miners/    the testnet GPU miner fleet on Vast.ai: fleet.example.json and its README; scripts/vast-fleet.py reconciles it
bundles/prefix/       the Zcash testnet history bundle: format (FORMAT.md), harvest, import checks (testnet-prefix*.yml)
bundles/state/        the state bundles: format (FORMAT.md: ycash-state/1 testnet, /2 and /3 mainnet, /3 in 1 GiB parts; kogany-state), verify.py, mainnet/ (the snapshot tools), the offline tests
bundles/zcash-params/ the mirrored Zcash parameter files' checksums (zcash-params.yml)
.github/workflows/    ci, the security scans, node-image (the ycashd image), lightwalletd-image, yolo-image, quote-image (the pool quote agent), miner-image (the testnet GPU miner), prefix-frame-image, faucet-image (the testnet faucet, for the x402 host), value-pools-image (the explorer host's value-pools page), testnet-prefix(-import), mainnet-prefix(-import), zcash-params
keys/                 public keys only: ycash-release.pub, the Ycash release minisign key for release SHA256SUMS (its README)
docs/eks-runbook.md   EKS: empty account → smoke green, cost, rollback, open decisions
docs/try-it.md        the tester's guide to the demo kit (the wallet's screens, the walk, troubleshooting)
docs/x402-host-threats.md  the x402 host: what an attacker gains, the abuse cases and the limits that answer each
docs/plans/           ycash-infra-plan.md (phases K0–K4, decisions, status)
```
