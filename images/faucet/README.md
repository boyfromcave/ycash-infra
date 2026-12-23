# images/faucet — the faucet (kind demo and testnets)

## In plain words

A faucet is a small web page that gives out free coins of a practice network, so that people can try
a wallet without buying anything. This image is that page and the program behind it. It runs in two
ways: on a laptop's demo chain (where it also mines blocks on request), and on the public Ycash
testnets, where it only ever sends a fixed, small amount of worthless testnet YEC, limits how often
any one visitor or address can ask, and stops by itself if it is ever pointed at anything but a
testnet. It never holds the wallet's secret words itself; the testnet node that pays does.

## Two modes (`FAUCET_MODE`)

| | `regtest` (default) | `testnet` |
|---|---|---|
| Where | `charts/ycash-lightwallet` `regtest.faucet` (kind demo, `docs/try-it.md`), at `/faucet/` | `charts/ycash-testnet` `faucet` (plan §6.2), on its own host per network; the x402 host (`infra/testnet-seeds`, a network's `x402`) at `/faucet/` |
| Pays from | the in-cluster miner's wallet | the first Sapling address of its own wallet node (`<release>-faucet-node`), restored from a recovery phrase in a Secret (`-mnemonicfile`) |
| Routes | page, `/send`, `/fund`, `/fund_t`, `/address`, `/mine`, `/reorg`, `/info`, `/params/`, `/metrics` | page, `/info`, `/challenge`, `/send`, `/metrics` (inside the cluster only), `/params/` only with `PARAMS_ENABLED=1` |
| Amount | chosen by the caller (up to 1,000 YEC) | fixed (`AMOUNT_ZAT`, 1 YEC by default) |
| Limits | one action per `RATE_SECONDS` | per client IP (`PER_IP_LIMIT` per `PER_IP_WINDOW`; IPv6 per /64, from the gateway's `X-Forwarded-For` entry, `TRUSTED_PROXY_HOPS`), per recipient (`PER_ADDR_*`), `DAILY_CAP_ZAT` in any 24 h, one payment at a time and `RATE_SECONDS` apart, an optional proof-of-work challenge (`POW_BITS` leading zero bits of SHA-256, solved by the page) |
| Pays to | a regtest transparent or Sapling address | a transparent, post-quantum (Falcon `tqf…` / SLH-DSA `tqs…`, a `TX_PQPKH` output) or Sapling address of the network, or a Bonsai (`tqb…`) or multisig (`tqk…`) one once the node says it can be used (below), by `z_sendmany` from the Sapling address: `AllowRevealedRecipients` for a transparent or post-quantum recipient, `FullPrivacy` for a Sapling one |
| Safety | regtest only | pays nothing unless the node's `getblockchaininfo.chain` is `test` and its `testnetprofile` is `FAUCET_PROFILE`; the node validates every address (`validateaddress`, `z_validateaddress`); node errors stay in the log |

**The sweep (testnet mode, `SWEEP_FROM`).** On the x402 host the paid API's `payTo` is a
transparent address of the faucet's own wallet, so what agents pay comes back to the faucet. Every
`SWEEP_SECONDS` (600) the faucet checks those addresses (`SWEEP_FROM`, comma separated) and merges
their coins into the Sapling address it pays from (`z_mergetoaddress`, the node's fee,
`AllowRevealedSenders`: the senders are the wallet's own addresses), never while a payment is in
flight; `faucet_swept_zat_total` counts it. It takes only coins at least `SWEEP_MIN_CONF` (2) deep,
so it never spends a payment the x402 facilitator may still be observing with `gettxout`, and never a
coin below `SWEEP_DUST_ZAT` (5,000 zat, the ZIP 317 marginal fee: `payTo` is public and anyone can
send it dust), at most 50 per merge, the largest first; the others are locked (`lockunspent`) for the
merge and unlocked after it. When what it may take is below `SWEEP_MIN_ZAT` (0.01 YEC), or would not
cover the merge's fee (5,000 zat per input and per Sapling output), the cycle does nothing and logs
nothing. It sweeps nothing on any chain but the testnet profile it is set to. Empty `SWEEP_FROM`
(the default) = off.

**Sapling no-deposit (called withdraw-only up to 6.25.0-beta6; testnet mode).** From a network's
Sapling no-deposit height (ycashd `doc/yugen-node.md`, "Sapling no-deposit") no transaction may add
value to Sapling. The faucet reads `getblockchaininfo.saplingNoDeposit` at every payment and sweep, or
`saplingWithdrawOnly`, the name a node up to 6.25.0-beta6 gives that field (no height is written here;
a network without the height has neither field and nothing changes) and treats Sapling as closed
from `nextblock`, or already `SAPLING_CLOSE_EARLY_BLOCKS` (10) blocks before the height, so a shield
or sweep sent just before it cannot be mined across it. Once closed:

- the sweep into Sapling stops (a merge into Sapling is a deposit). Instead, when at least
  `CONSOLIDATE_MIN_COINS` (10) of `payTo`'s ripe coins are each below one payment, they are merged
  transparent to transparent into the first `SWEEP_FROM` address (`AllowFullyTransparent`, the
  sweep's coin rules), so that one payment's 50 inputs can cover it;
- a transparent or post-quantum recipient is paid from the wallet's transparent coins:
  `z_sendmany ANY_TADDR` (`AllowFullyTransparent`, `SWEEP_MIN_CONF` deep), with the coins chosen as
  the sweep chooses them: no dust below `SWEEP_DUST_ZAT`, no coinbase, at most `SWEEP_MAX_INPUTS`,
  the largest first, and enough to cover the payment and a fee bound. The fee bound is 500 zat per
  ZIP 317 logical action, at least 3 actions (a post-quantum payee's 44-byte output and the 34-byte
  P2PKH change), which is above what the default `-feepolicy=peroutput` charges too. Every other coin
  at that depth is locked (`lockunspent`) around the send. The change goes to a fresh transparent
  address of the wallet (ycashd without `-sendchangeback`), and `ANY_TADDR` spends it again, so
  nothing is stranded and no node option is needed;
- the payment falls back to the Sapling address (a withdrawal, still valid) only when nothing was
  sent: those coins cannot cover it, the node's coin selection reports insufficient funds, or the
  operation was cancelled;
- any other outcome is **unknown**, on every path (Sapling too, before and after the height): an
  operation that failed after it was built (the node records the transaction in its wallet before the
  mempool accepts it, so it may still be broadcast), one that does not finish within
  `OP_TIMEOUT_SECONDS` (300), any RPC or transport error while following it (an HTTP 503 from a full
  work queue included), or no answer to the call itself. The request then
  gets HTTP 202 (`"status": "unknown"`), counts against every limit as paid (it is never paid
  twice), and `faucet_requests_total{kind="unsettled"}` counts it. While the operation may still run,
  the held-back coins stay locked and no other transparent payment or consolidation is made, until
  the operation is final, the node no longer knows it, or 30 minutes pass;
- every coin the faucet locks (`lockunspent`, around a payment or a sweep) is written first to
  `HELD_FILE` and removed once unlocked. The node's locks are in memory and outlive the faucet, so at
  start the faucet lifts exactly the coins that file lists, never others, and not while the node
  still runs an operation (`z_listoperationids` queued or executing: a node that outlived the faucet
  may still run the payment). It tries again every probe cycle until it can. The node itself also
  locks the coins of a running operation; those are never in the file. The x402 host mounts
  `NET/x402/faucet` at `/state` (`HELD_FILE=/state/held.json`); the testnet chart uses its emptyDir
  (`/tmp/faucet-held.json`, kept across a container restart). Empty `HELD_FILE` = not kept;
- a Sapling recipient is paid from the Sapling address only (Sapling to Sapling stays valid). When
  that address cannot cover one payment the request gets HTTP 409, checked before it takes the
  rate-limit slot, with a plain-language reason that offers a post-quantum (`tqf…`/`tqs…`) or
  transparent address instead. The visitor's limits are not used up, and
  `faucet_requests_total{kind="refused"}` counts it;
- nothing is shielded into Sapling (`z_shieldcoinbase` would be refused);
- `/info` carries `saplingNoDeposit` (`height`, and `active`, the faucet's own state, so it turns
  true with the early close, before the node's `nextblock`) and `saplingAvailable`. `available` also
  counts what the transparent coins can pay in one transaction (the same rule, net of the fee bound).
  The page says so, and `/metrics` adds `faucet_sapling_no_deposit` and
  `faucet_transparent_payable_zat`.

To top the faucet up from then on, send to a transparent address of its wallet (`payTo`), or Sapling
to Sapling into its Sapling address: a transparent or post-quantum wallet can no longer fund a
Sapling address.

**Bonsai and multisig addresses (testnet mode).** The faucet asks the node at every payment
(`getblockchaininfo.pqfeatures.bonsai` / `.multisig`) and pays a `tqb…` or `tqk…` address only when
`nextblock` is true. Before that the request gets HTTP 409 with a plain-language reason that names the
height (`useheight`); without the entry, or on a node before beta7, which has no `pqfeatures`, the kind
counts as not available. The visitor's limits are not used up, and
`faucet_requests_total{kind="refused"}` counts it. No height is written here.

The testnet mode pays testnet YEC only, never YED (users mint YED themselves). Its limits live in
memory, so the chart runs one replica; a restart forgets the per-IP and per-address windows, which the
daily cap still bounds. Its metrics (`faucet_balance_zat`, `faucet_paid_zat_total`,
`faucet_paid_zat_24h`, `faucet_chain_ok`) feed the chart's alerts.

## Files

| File | What |
|---|---|
| `faucet.py` | the server, both modes (Python standard library only) |
| `index.html`, `app.js` | the regtest page |
| `testnet.html`, `testnet.js` | the testnet page (solves the challenge with WebCrypto) |
| `fetch-params.py` | the init container that fills the Sapling proving files' volume (SHA-256 checked) |
| `tests/test_faucet.py` | offline tests against a stand-in node: `make services-test` |

Build: `make image-faucet` (`ycash/faucet:local`). Published by `.github/workflows/faucet-image.yml`
(by hand, from `upgrade/vault`, after the offline tests) as `ghcr.io/<owner>/ycash-faucet`, with build
provenance; the x402 host's `x402.faucet_image` and the testnet chart's `images.faucet` take it by digest.
