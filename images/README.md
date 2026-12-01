# images/

| Image | Dockerfile | Context |
|---|---|---|
| `ycash/ycashd` | `ycash6/contrib/docker/ycashd/Dockerfile` (in the node repo; `ycash-dd` has the same for the v4.5.0 line) | the node tree |
| `ycash/lightwalletd` (`ghcr.io/<owner>/lightwalletd`) | `lightwalletd-dd/Dockerfile` (in its repo; published from one commit by `lightwalletd-image.yml` for the testnet lightwallet host, `infra/testnet-seeds/README.md` "The lightwallet") | the lightwalletd tree at one commit |
| `ycash/yindex` | `images/yindex/Dockerfile` | this repo |
| `ycash/web` | `images/web/Dockerfile` | `yew/web` after `npm run build` |
| `ycash/faucet` | `images/faucet/Dockerfile` ([README](faucet/README.md): the kind demo's regtest faucet and a testnet's faucet) | `images/faucet` |
| `ycash/testnet-status` | `images/testnet-status/Dockerfile` ([README](testnet-status/README.md): a testnet's probe and status page) | `images/testnet-status` |
| `ycash/prefix-frame` (`ghcr.io/<owner>/ycash-prefix-frame`) | `images/prefix-frame/Dockerfile` ([README](prefix-frame/README.md): the testnet prefix restore, download + SHA256SUMS pin + minisign + frame.py; published by `prefix-frame-image.yml`) | this repo (root) |
| `ghcr.io/<owner>/yolo` | `images/yolo/Dockerfile` (the stratum pool for the testnet pool host, `infra/testnet-seeds/README.md` "The pool"; published by `yolo-image.yml`) | the yolo tree at one commit |
| `ghcr.io/<owner>/ycash-quote` | `images/quote/Dockerfile` (the Yellowback pool quote agent beside the pool's node, `infra/testnet-seeds/README.md` "Pool quotes"; published by `quote-image.yml`) | the ycash6 tree at one commit |
| `ghcr.io/<owner>/ycash-attest` | `images/attest/Dockerfile` (the Yellowback price attestor agent, one container per seat and a subscribe agent, on the testnet attestor hosts, `infra/testnet-seeds/README.md` "The attestors"; published by `attest-image.yml`) | the ycash6 tree at one commit |
| `ghcr.io/<owner>/ycash-miner` | `images/miner/Dockerfile` ([README](miner/README.md): the testnet GPU miner launcher, no miner binary: it downloads lolMiner at start and checks its pinned SHA-256; published by `miner-image.yml`) | `images/miner` |
| `ycash/inzyght` | `images/inzyght/Dockerfile` ([README](inzyght/README.md): the Inzyght block explorer, cloned at one commit inside the build, with a few one-line build edits; for the explorer stack, `explorer/`). **Local builds only, never pushed**: Inzyght has no licence file yet | `images/inzyght` |
| `ycash/value-pools` (`ghcr.io/<owner>/ycash-value-pools`) | `images/value-pools/Dockerfile` ([README](value-pools/README.md): the value-pools page of an explorer host, our own service beside Inzyght, Python's standard library; published by `value-pools-image.yml`) | `images/value-pools` |
| `ghcr.io/<owner>/yugen-bundler` | `images/yugen-bundler/Dockerfile` (yugen-bundlerd, the Yugen bundling node, and b2verify, System B's verifier that every Yugen node mounts; both cloned at pinned public commits inside the build; `infra/testnet-seeds/README.md` "The Yugen hosts"; published by `yugen-bundler-image.yml`) | `images/yugen-bundler` |
| `ghcr.io/<owner>/yugen-hostd` | `images/yugen-hostd/Dockerfile` (yugen-hostd, the Yugen mailbox / PIR host of lightwalletd-dd, cloned at one public commit inside the build; published by `yugen-hostd-image.yml`) | `images/yugen-hostd` |
| `ycash/personas` | `images/personas/Dockerfile` | see the file |

The node and lightwalletd images are owned by their repositories (rule 5 in AGENTS.md); this
directory holds only what is net new here.
