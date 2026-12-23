#!/usr/bin/env python3
"""The faucet, in one of two modes (FAUCET_MODE).

regtest (the default): the kind demo's faucet (plan §2 Demo), yew/web/scripts/fund-helper.py's logic
as a container behind the gateway at /faucet/, speaking JSON-RPC over HTTP to the node's RPC Service
(no kubectl, no ycash-cli). It spends the in-cluster node's wallet, which is the miner's. The
lightwallet chart renders it only when regtest.faucet.enabled. Its routes are listed below.

testnet: the public faucet of one Ycash testnet (charts/ycash-testnet faucet.enabled; workspace
testnet plan §6.2). It pays a fixed amount of testnet YEC from the Sapling address of its own wallet
node (restored from a recovery phrase the operator mounts as a Secret; this process never sees the
phrase) and nothing else: no mining, no reorg, no node address, no free amounts. From the node's
Sapling no-deposit height (called withdraw-only up to 6.25.0-beta6; getblockchaininfo.saplingNoDeposit,
or an older node's name of that field, see no_deposit_info; no value may enter Sapling;
SAPLING_CLOSE_EARLY_BLOCKS before it) it no longer sweeps or shields into Sapling: a
transparent or post-quantum recipient is paid from the wallet's transparent coins first (ANY_TADDR,
the coins chosen as the sweep chooses them, so change anywhere in the wallet is found again), then
from the Sapling address; a Sapling recipient only from the Sapling address (Sapling to Sapling stays
valid), and when that cannot cover a payment it is refused in plain words with a post-quantum
(tqf…/tqs…) or transparent address offered instead. Per-IP and
per-address windows, a daily cap, one payment at a time, and an optional proof-of-work challenge
limit it; the node must report chain "test" (and FAUCET_PROFILE, when set) or nothing is paid. The
routes are in testnet_route() below.

The regtest routes:

  GET /faucet/                                   the page: paste an address → Send 2 YEC, Mine 1 block,
                                                 the node's address to send back to, the tip height
  GET /faucet/send?addr=<a>&zat=<n>[&memo=<m>]   public or private detected by the address prefix
  GET /faucet/fund?addr=<yregtestsapling1…>&zat  z_sendmany from the node's Sapling address (shields
                                                 coinbase first when short); &memo=<text>
  GET /faucet/fund_t?addr=<sm…>&zat=<n>          sendtoaddress (z_sendmany NoPrivacy when refused)
  GET /faucet/address                            a fresh transparent address of the node's wallet
  GET /faucet/mine?n=1                           generate n blocks (1..10)
  GET /faucet/reorg?depth=<d>|height=<h>         invalidateblock + generate (the W3 reorg)
  GET /faucet/info                               JSON: tip, mempool size, node address, limits
  GET /faucet/params/<file>                      the Sapling proving files from $PARAMS_DIR (the
                                                 PVC the init container filled; SHA-256 checked)
  GET /faucet/metrics                            Prometheus text: the node probe (tip, RPC latency),
                                                 the faucet's request counters

The acting routes (send/fund/fund_t/mine/reorg) are limited to one request per $RATE_SECONDS
(default 5) across all callers: 429 + Retry-After otherwise. The `/faucet` prefix is stripped
so the same handler serves a plain mount too.
"""
import base64
import collections
import hashlib
import hmac
import http.server
import ipaddress
import json
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

RPC_URL = os.environ.get("RPC_URL", "http://localhost:18832/")
RPC_USER = os.environ.get("RPC_USER", "ycash")
RPC_PASSWORD = os.environ.get("RPC_PASSWORD", "")
PARAMS_DIR = os.environ.get("PARAMS_DIR", "/params")
PORT = int(os.environ.get("PORT", "8080"))
RATE_SECONDS = float(os.environ.get("RATE_SECONDS", "5"))
WALLET_URL = os.environ.get("WALLET_URL", "/")          # where the page links the wallet
PREFIX = "/faucet"
PARAM_FILES = ("sapling-spend.params", "sapling-output.params")
HERE = os.path.dirname(os.path.abspath(__file__))

# ---- testnet mode (FAUCET_MODE=testnet; charts/ycash-testnet faucet.*) -------------------------
MODE = os.environ.get("FAUCET_MODE", "regtest")
if MODE not in ("regtest", "testnet"):
    raise SystemExit(f"FAUCET_MODE={MODE!r}: regtest or testnet")
# the /params/ route: the kind demo's wallet needs it; on a testnet only where the operator turns it on
PARAMS_ENABLED = os.environ.get("PARAMS_ENABLED", "1" if MODE == "regtest" else "0") == "1"
NETWORK_NAME = os.environ.get("NETWORK_NAME", "testnet")      # shown on the page (testnet-yb-fast, ...)
FAUCET_PROFILE = os.environ.get("FAUCET_PROFILE", "")         # the node's getblockchaininfo.testnetprofile must equal it
FAUCET_FROM = os.environ.get("FAUCET_FROM", "")               # the paying Sapling address; empty = the wallet's first
AMOUNT_ZAT = int(os.environ.get("AMOUNT_ZAT", "100000000"))   # one payment (1 YEC), fixed
PER_IP_LIMIT = int(os.environ.get("PER_IP_LIMIT", "1"))       # payments per client IP (IPv6: per /64) ...
PER_IP_WINDOW = float(os.environ.get("PER_IP_WINDOW", "86400"))   # ... in this many seconds
PER_ADDR_LIMIT = int(os.environ.get("PER_ADDR_LIMIT", "1"))   # payments per recipient address ...
PER_ADDR_WINDOW = float(os.environ.get("PER_ADDR_WINDOW", "86400"))
DAILY_CAP_ZAT = int(os.environ.get("DAILY_CAP_ZAT", "10000000000"))   # all payments in any 24 h (100 YEC)
POW_BITS = int(os.environ.get("POW_BITS", "0"))               # leading zero bits of the challenge; 0 = off
POW_TTL = 600
# how many proxies in front append to X-Forwarded-For: 1 = the gateway (Envoy writes the peer it saw and
# drops a client-supplied header, charts/ycash-lightwallet routes.yaml), 0 = use the TCP peer
TRUSTED_PROXY_HOPS = int(os.environ.get("TRUSTED_PROXY_HOPS", "1"))
DAY = 86400.0
# The x402 host (ycash-infra infra/testnet-seeds/README.md, "The x402 host"): what agents pay to the
# paid API's payTo, a transparent address of this faucet's own wallet, is merged back into the
# Sapling address the faucet pays from, so the coins go round. Comma-separated transparent addresses
# of the wallet; empty = off. A sweep runs when the coins it may take hold at least SWEEP_MIN_ZAT, at
# most every SWEEP_SECONDS, never while a payment is in flight.
SWEEP_FROM = [a for a in os.environ.get("SWEEP_FROM", "").split(",") if a]
SWEEP_MIN_ZAT = int(os.environ.get("SWEEP_MIN_ZAT", "1000000"))      # 0.01 YEC
SWEEP_SECONDS = float(os.environ.get("SWEEP_SECONDS", "600"))
# Only coins at least this deep are swept. The x402 facilitator proves a payment by reading its payTo
# output with gettxout (x402-ycash packages/ycash/src/exact/facilitator/scheme.ts, observe/evidence):
# once the sweep spends that output, a settle still observing it, or resumed, sees nothing and reports
# a paid payment as unseen. The facilitator here asks for at most 1 confirmation (seedctl-x402,
# confirmations.maximum), so a coin 2 deep has already given every settle its answer.
SWEEP_MIN_CONF = int(os.environ.get("SWEEP_MIN_CONF", "2"))
# payTo is public, so anyone can send it dust. A coin worth less than this (the ZIP 317 marginal fee:
# it costs more to spend than it carries) is never swept, so dust cannot make every merge cost more
# than it moves and stall the sweep; dust simply stays on payTo.
SWEEP_DUST_ZAT = int(os.environ.get("SWEEP_DUST_ZAT", "5000"))
SWEEP_MAX_INPUTS = 50
# A bound on the merge's fee, high enough for either -feepolicy: ZIP 317's 5,000 zat per logical action
# (each input, and the two Sapling outputs the builder pads to). A sweep worth no more is not made.
SWEEP_FEE_PER_ACTION_ZAT = 5000
# Sapling no-deposit (see the module doc): the faucet treats Sapling as closed this many blocks before
# the node's height, so a shield or sweep it sends just before cannot be mined at or above it.
SAPLING_CLOSE_EARLY_BLOCKS = int(os.environ.get("SAPLING_CLOSE_EARLY_BLOCKS", "10"))
# The fee bound of a transparent payment from no-deposit on, an upper bound under either -feepolicy:
# Ycash ZIP 317 (src/zip317.h MARGINAL_FEE 500 per logical action, 2 grace actions; transparent actions
# are max(input bytes / 150, output bytes / 34), rounded up) is 500 x max(3, inputs), since the outputs
# are a post-quantum payee (44 bytes) and P2PKH change (34 bytes) = 78 bytes = 3 actions and a P2PKH input
# is one; the default peroutput policy charges a flat 1,000 zat, which is lower.
TRANSPARENT_FEE_PER_ACTION_ZAT = 500
TRANSPARENT_OUTPUT_ACTIONS = 3
# From no-deposit on the sweep consolidates instead (t to t into the first SWEEP_FROM address): only
# when at least this many coins below one payment are ripe, so the coins one payment can take grow.
CONSOLIDATE_MIN_COINS = int(os.environ.get("CONSOLIDATE_MIN_COINS", "10"))
# How long a payment's operation is waited for; after that its outcome is unknown (see Unsettled).
OP_TIMEOUT_SECONDS = float(os.environ.get("OP_TIMEOUT_SECONDS", "300"))
# A held-back coin set whose operation's outcome was unknown is unlocked once the operation is final, the
# node no longer knows it, or after this long.
PENDING_UNLOCK_SECONDS = 1800
# a post-quantum coin (sq…/tq…/rq… then f, s, b for Bonsai or k for multisig): ANY_TADDR never spends one,
# so it is not counted
PQ_COIN_RE = re.compile(r"^[str]q[fsbk]")
# The address kinds of beta7 nodes that can be paid only once the node says so: classify's kind -> its entry in
# getblockchaininfo.pqfeatures and the name a visitor reads.
PQ_FEATURES = {"Bonsai": ("bonsai", "Bonsai addresses (tqb…)"),
               "multisig": ("multisig", "multisig addresses (tqk…)")}


def param_path(requested):
    """The file under PARAMS_DIR for a requested proving-file name, or None. The path is built from the
    PARAM_FILES entry, never from the request, and must resolve inside PARAMS_DIR (no symlink out)."""
    for name in PARAM_FILES:
        if requested == name:
            root = os.path.realpath(PARAMS_DIR)
            p = os.path.realpath(os.path.join(root, name))
            return p if p.startswith(root + os.sep) else None
    return None

_auth = base64.b64encode(f"{RPC_USER}:{RPC_PASSWORD}".encode()).decode()
_lock = threading.Lock()          # one acting request at a time, and the rate limit's clock
_last_act = 0.0
_counters = {"requests": 0, "acts": 0, "limited": 0, "errors": 0, "refused": 0, "unsettled": 0}
_probe = {"height": None, "seconds": None, "mempool": None, "ok": 0, "balance": None, "chain_ok": 0,
          "sapling_closed": 0, "sapling_nd_height": None, "t_balance": None}


class RpcError(RuntimeError):
    pass


class Refused(RuntimeError):
    """A request the faucet answers with its own plain-language reason (HTTP 409), not a node error."""


class OpFailed(RpcError):
    """The node's operation ended failed (or cancelled: nothing_sent). A failure after the transaction was
    built (a commit failure) may still have recorded it, so only a cancel or a coin-selection failure
    (selection_failure) means nothing was sent."""

    def __init__(self, msg, nothing_sent=False):
        super().__init__(msg)
        self.nothing_sent = nothing_sent


class Unsettled(RpcError):
    """A payment whose outcome is not known (the operation timed out, the node stopped answering while it
    ran, or it failed after building): it is counted as paid against the limits, never retried."""

    def __init__(self, msg, opid=None):
        super().__init__(msg)
        self.opid = opid


SELECTION_FAILURE_RE = re.compile(r"\bInsufficient\b[^.]*\bfunds\b")


def selection_failure(e):
    """The node's coin selection found too little (InvalidFunds: "Insufficient funds: have …" or
    "Insufficient transparent funds …"): nothing was built, nothing sent."""
    return bool(SELECTION_FAILURE_RE.search(str(e)))


def rpc(method, *params, timeout=120):
    body = json.dumps({"jsonrpc": "1.0", "id": "faucet", "method": method, "params": list(params)}).encode()
    req = urllib.request.Request(RPC_URL, data=body, headers={"Content-Type": "text/plain", "Authorization": "Basic " + _auth})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            out = json.load(r)
    except urllib.error.HTTPError as e:
        try:
            out = json.load(e)
        except ValueError:
            raise RpcError(f"{method}: HTTP {e.code}") from None
    if out.get("error"):
        raise RpcError(f"{method}: {out['error'].get('message', out['error'])}")
    return out["result"]


def wait_opid(opid, timeout=300):
    t0 = time.time()
    while time.time() - t0 < timeout:
        for st in rpc("z_getoperationstatus", [opid]):
            if st["status"] == "success":
                return st["result"]["txid"]
            if st["status"] == "failed":
                raise OpFailed(str(st.get("error")))
            if st["status"] == "cancelled":
                raise OpFailed(f"operation {opid} cancelled", nothing_sent=True)
        time.sleep(1)
    raise Unsettled(f"operation {opid} timed out", opid)


def node_zaddr():
    for a in rpc("z_listaddresses"):
        if a.startswith("yregtestsapling1"):
            return a
    return rpc("z_getnewaddress", "sapling")


def private_balance(zaddr, minconf=1):
    return float(rpc("z_getbalance", zaddr, minconf))


def ensure_private(zaddr, need_yec):
    if private_balance(zaddr) >= need_yec:
        return
    # fee null (the node's policy), the default limit (50), no memo; the coinbases sit on many of
    # the account's own t-addresses, which the default privacy policy refuses to link.
    r = rpc("z_shieldcoinbase", "*", zaddr, None, 50, "", "AllowLinkingAccountAddresses")
    txid = wait_opid(r["opid"])
    log(f"shielded {r['shieldingValue']} YEC in {txid}; waiting for a confirmation")
    t0 = time.time()
    while private_balance(zaddr) < need_yec:
        if time.time() - t0 > 300:
            raise RpcError("shielded coinbase did not confirm")
        time.sleep(2)


def fund(addr, zat, memo=None):
    yec = zat / 1e8
    zaddr = node_zaddr()
    ensure_private(zaddr, yec + 0.001)
    out = {"address": addr, "amount": f"{yec:.8f}"}
    if memo:
        out["memo"] = memo.encode().hex()
    # fee null = ZIP-317 (6.22 refuses an explicit 0.0001)
    r = rpc("z_sendmany", zaddr, [out], 1, None, "AllowLinkingAccountAddresses")
    txid = wait_opid(r if isinstance(r, str) else r.get("opid"))
    log(f"sent {yec} YEC to {addr} in {txid}")
    return txid


def fund_t(addr, zat):
    yec = zat / 1e8
    try:
        txid = rpc("sendtoaddress", addr, round(yec, 8))
    except RpcError as e:
        log(f"sendtoaddress refused ({e}); z_sendmany instead")
        zaddr = node_zaddr()
        ensure_private(zaddr, yec + 0.001)
        r = rpc("z_sendmany", zaddr, [{"address": addr, "amount": f"{yec:.8f}"}], 1, None, "NoPrivacy")
        txid = wait_opid(r if isinstance(r, str) else r.get("opid"))
    log(f"sent {yec} YEC to transparent {addr} in {txid}")
    return txid


def reorg(depth=None, height=None):
    old_tip = int(rpc("getblockcount"))
    h = int(height) if height is not None else old_tip - int(depth)
    if h < 1 or h > old_tip:
        raise ValueError(f"height {h} not in 1..{old_tip}")
    rpc("invalidateblock", rpc("getblockhash", h))
    want = old_tip + 1
    rpc("generate", want - int(rpc("getblockcount")))
    t0 = time.time()
    while int(rpc("getblockcount")) < want:
        if time.time() - t0 > 120:
            raise RpcError("the new branch did not grow")
        time.sleep(1)
    new_tip = int(rpc("getblockcount"))
    log(f"reorg: invalidated height {h} (old tip {old_tip}), new tip {new_tip}")
    return {"oldTip": old_tip, "invalidated": h, "newTip": new_tip}


def probe():
    """The node probe behind /metrics and the page's tip: one getblockcount, timed."""
    t0 = time.time()
    try:
        h = int(rpc("getblockcount", timeout=10))
        _probe.update(height=h, seconds=time.time() - t0, ok=1)
        _probe["mempool"] = len(rpc("getrawmempool", timeout=10))
        if MODE == "testnet":
            check_chain()
            _probe["chain_ok"] = 1
            _probe["balance"] = round(float(rpc("z_getbalance", source_address(), 1, timeout=30)) * 1e8)
            if sapling_closed():
                _probe["t_balance"] = transparent_capacity()
    except Exception as e:  # noqa: BLE001
        if MODE == "testnet":
            _probe["chain_ok"] = 0
        _probe["ok"] = 0
        log(f"probe failed: {e}")


# Coins this process has locked (lockunspent) and not unlocked yet, persisted to HELD_FILE before each lock
# (write-ahead) so that a run stopped mid-payment or mid-sweep has its locks lifted by the next one. The
# node's locks are in memory and outlive the faucet; the node itself also locks the coins of a running
# operation (LockSpendable), which this list never names. Empty HELD_FILE = not persisted.
HELD_FILE = os.environ.get("HELD_FILE", "")
_held = []
_stale = []        # read from HELD_FILE at start: a previous run's locks, lifted once no operation runs


def _save_held():
    if not HELD_FILE:
        return
    try:
        tmp = HELD_FILE + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(_held + [c for c in _stale if c not in _held], fh)
        os.replace(tmp, HELD_FILE)
    except OSError as e:
        log(f"could not write {HELD_FILE}: {e}")


def hold_coins(hold):
    """lockunspent the coins, recorded in HELD_FILE first."""
    _held.extend(c for c in hold if c not in _held)
    _save_held()
    rpc("lockunspent", False, hold, timeout=30)


def _unlock(hold, what):
    try:
        rpc("lockunspent", True, hold, timeout=30)
        freed = list(hold)
    except RpcError as e:
        # the node refuses the whole batch for one coin (a YED-locked outpoint): one by one, as unlock_stale
        log(f"could not unlock {len(hold)} coin(s) held back {what} at once: {e}")
        freed = []
        for c in hold:
            try:
                rpc("lockunspent", True, [c], timeout=30)
                freed.append(c)
            except Exception as e1:  # noqa: BLE001
                log(f"held-back coin {c['txid']}:{c['vout']} not unlocked: {e1}")
    except Exception as e:  # noqa: BLE001
        log(f"could not unlock {len(hold)} coin(s) held back {what}: {e}")
        return False
    _held[:] = [c for c in _held if c not in freed]
    _save_held()
    return len(freed) == len(hold)


def load_stale():
    """At start: the coins a previous run recorded as locked."""
    global _stale
    if not HELD_FILE or not os.path.exists(HELD_FILE):
        return
    try:
        with open(HELD_FILE) as fh:
            _stale = [{"txid": str(c["txid"]), "vout": int(c["vout"])} for c in json.load(fh)]
    except (OSError, ValueError, KeyError, TypeError) as e:
        log(f"could not read {HELD_FILE}: {e}")


def unlock_stale():
    """Unlock exactly the coins a previous run left locked (load_stale), but not while the node runs an
    operation (z_listoperationids queued or executing): a node that outlived the faucet may still run
    the payment those locks were made for. Retried every prober cycle until done. Returns how many."""
    global _stale
    if not _stale:
        return 0
    if rpc("z_listoperationids", "queued", timeout=30) or rpc("z_listoperationids", "executing", timeout=30):
        return 0
    stale, done = list(_stale), 0
    try:
        rpc("lockunspent", True, stale, timeout=30)
        done = len(stale)
    except RpcError:
        for c in stale:          # one by one: a coin the wallet no longer knows is refused alone
            try:
                rpc("lockunspent", True, [c], timeout=30)
                done += 1
            except RpcError as e:
                log(f"stale lock {c['txid']}:{c['vout']} not lifted: {e}")
    _stale = []
    _save_held()
    log(f"lifted {done} lock(s) a previous run left")
    return done


def prober():
    while True:
        probe()
        # the held-coin lists (_held, _stale, _pending) and HELD_FILE change only under _lock, as in a
        # payment or a sweep: lifting locks mid-sweep would let z_mergetoaddress take coins it was not
        # planned to take. Busy: next cycle.
        if _lock.acquire(blocking=False):
            try:
                if MODE == "testnet":
                    try:
                        unlock_stale()
                    except Exception as e:  # noqa: BLE001
                        log(f"could not lift stale locks: {e}")
                try:
                    settle_pending()
                except Exception as e:  # noqa: BLE001
                    log(f"settling held-back coins failed: {e}")
            finally:
                _lock.release()
        try:
            maybe_sweep()
        except Exception as e:  # noqa: BLE001
            log(f"sweep failed: {e}")
        time.sleep(15)


def log(msg):
    print("faucet:", msg, flush=True)


# ---- testnet mode: limits, the challenge, the payment -------------------------------------------

class Windows:
    """At most `limit` events per key in any `window` seconds (a sliding window, in memory: a restart
    forgets it, which the per-address window and the daily cap bound)."""

    def __init__(self, limit, window):
        self.limit, self.window = limit, window
        self.hits = collections.defaultdict(collections.deque)

    def _trim(self, key, now):
        q = self.hits[key]
        while q and q[0] <= now - self.window:
            q.popleft()
        if not q:
            del self.hits[key]
        return q

    def retry_after(self, key, now):
        """0 when one more event is allowed now, else the seconds until it is."""
        if self.limit <= 0:
            return 0
        q = self._trim(key, now) if key in self.hits else ()
        if len(q) < self.limit:
            return 0
        return max(1, int(q[0] + self.window - now) + 1)

    def record(self, key, now):
        self.hits[key].append(now)


class Cap:
    """The total paid in any `window` seconds stays at or below `cap` zatoshis."""

    def __init__(self, cap, window=DAY):
        self.cap, self.window = cap, window
        self.paid = collections.deque()           # (time, zat)

    def total(self, now):
        while self.paid and self.paid[0][0] <= now - self.window:
            self.paid.popleft()
        return sum(z for _, z in self.paid)

    def allows(self, zat, now):
        return self.cap <= 0 or self.total(now) + zat <= self.cap

    def record(self, zat, now):
        self.paid.append((now, zat))


def client_key(peer, xff, hops=None):
    """The rate-limit key of a request: the address `hops` proxies back in X-Forwarded-For (the gateway
    appends the peer it saw), the TCP peer without one; an IPv6 address counts as its /64."""
    hops = TRUSTED_PROXY_HOPS if hops is None else hops
    ip = peer
    if hops > 0:
        parts = [p.strip() for p in (xff or "").split(",") if p.strip()]
        if len(parts) >= hops:
            ip = parts[-hops]
    try:
        a = ipaddress.ip_address(ip)
    except ValueError:
        return ip[:64]
    if a.version == 6:
        if a.ipv4_mapped:
            return str(a.ipv4_mapped)
        return str(ipaddress.ip_network(f"{a}/64", strict=False))
    return str(a)


_pow_key = os.urandom(32)
_pow_used = {}                    # challenge -> expiry (single use)


def _pow_mac(body):
    return hmac.new(_pow_key, body.encode(), hashlib.sha256).hexdigest()[:32]


def new_challenge(now=None):
    body = f"{int(now if now is not None else time.time())}.{os.urandom(12).hex()}"
    return f"{body}.{_pow_mac(body)}"


def leading_zero_bits(digest):
    n = 0
    for b in digest:
        if b == 0:
            n += 8
            continue
        n += 8 - b.bit_length()
        break
    return n


def check_pow(challenge, nonce, bits=None, now=None):
    """None when (challenge, nonce) is a fresh, unused solution with `bits` leading zero bits of
    SHA-256(challenge ":" nonce); else the reason. A solved challenge is spent."""
    bits = POW_BITS if bits is None else bits
    if bits <= 0:
        return None
    now = time.time() if now is None else now
    for c, exp in list(_pow_used.items()):
        if exp < now:
            del _pow_used[c]
    if not challenge or not nonce or len(nonce) > 32 or not re.fullmatch(r"[0-9A-Za-z]+", nonce):
        return "a solved challenge, please (reload the page)"
    parts = challenge.split(".")
    if len(parts) != 3 or not hmac.compare_digest(_pow_mac(f"{parts[0]}.{parts[1]}"), parts[2]):
        return "unknown challenge (reload the page)"
    try:
        ts = int(parts[0])
    except ValueError:
        return "unknown challenge (reload the page)"
    if not 0 <= now - ts <= POW_TTL:
        return "the challenge expired (reload the page)"
    if challenge in _pow_used:
        return "that challenge was used already (reload the page)"
    if leading_zero_bits(hashlib.sha256(f"{challenge}:{nonce}".encode()).digest()) < bits:
        return "the challenge is not solved"
    _pow_used[challenge] = ts + POW_TTL
    return None


_ip_windows = Windows(PER_IP_LIMIT, PER_IP_WINDOW)
_addr_windows = Windows(PER_ADDR_LIMIT, PER_ADDR_WINDOW)
_cap = Cap(DAILY_CAP_ZAT)
_paid_total = 0
_source = None
_last_sweep = 0.0
_swept_total = 0


def no_deposit_info(info):
    """getblockchaininfo's Sapling no-deposit object ({height, nextblock}); {} where the network has no such
    height. Up to 6.25.0-beta6 the node calls the field saplingWithdrawOnly: read the new name, then that one."""
    return info.get("saplingNoDeposit") or info.get("saplingWithdrawOnly") or {}


def check_chain():
    """Refuse to pay unless the node is on a testnet (chain "test") and, with FAUCET_PROFILE, on that one."""
    info = rpc("getblockchaininfo", timeout=10)
    if info.get("chain") != "test":
        raise RpcError(f"the node reports chain {info.get('chain')!r}, not test: refusing to pay")
    if FAUCET_PROFILE and info.get("testnetprofile") != FAUCET_PROFILE:
        raise RpcError(f"the node is on testnet profile {info.get('testnetprofile')!r}, not {FAUCET_PROFILE!r}: refusing to pay")
    # Sapling no-deposit (ycashd doc/yugen-node.md): present only where the network has the height;
    # nextblock = the next block is at or above it, so nothing may add value to Sapling any more
    nd = no_deposit_info(info)
    early = nd.get("height") is not None and info.get("blocks") is not None and \
        int(info["blocks"]) + 1 >= int(nd["height"]) - SAPLING_CLOSE_EARLY_BLOCKS
    closed = 1 if (nd.get("nextblock") or early) else 0
    if closed and not _probe["sapling_closed"]:
        log(f"Sapling no-deposit from height {nd.get('height')}: no sweep or shielding into Sapling; "
            "transparent and post-quantum requests are paid from the wallet's transparent coins first, Sapling ones while the Sapling address lasts")
    _probe["sapling_closed"], _probe["sapling_nd_height"] = closed, nd.get("height")
    return info


def sapling_closed():
    """The next block is at or above the Sapling no-deposit height (as the last check_chain saw it)."""
    return bool(_probe["sapling_closed"])


def coin_zat(c):
    return int(c["amountZat"]) if "amountZat" in c else round(float(c["amount"]) * 1e8)


def transparent_fee(n_inputs):
    return TRANSPARENT_FEE_PER_ACTION_ZAT * max(TRANSPARENT_OUTPUT_ACTIONS, n_inputs)


def transparent_coins():
    """The wallet's transparent coins a payment may take, largest first (the sweep's rules: at least
    SWEEP_MIN_CONF deep, not dust, not coinbase, not locked, not post-quantum, at most SWEEP_MAX_INPUTS),
    and every other free coin at that depth (to lock around the payment)."""
    coins = rpc("listunspent", SWEEP_MIN_CONF, 9999999, timeout=30)
    locked = {(c["txid"], c["vout"]) for c in rpc("listlockunspent", timeout=30)}
    free = [c for c in coins if (c["txid"], c["vout"]) not in locked and not c.get("generated")
            and c.get("spendable", True) and not PQ_COIN_RE.match(c.get("address", ""))]
    ripe = sorted((c for c in free if coin_zat(c) >= SWEEP_DUST_ZAT), key=coin_zat, reverse=True)[:SWEEP_MAX_INPUTS]
    return ripe, free


def transparent_capacity():
    """The largest payment the transparent coins can make in one transaction, net of its fee bound."""
    ripe, _ = transparent_coins()
    return max(0, sum(coin_zat(c) for c in ripe) - transparent_fee(len(ripe)))


def transparent_plan(zat):
    """The fewest of the largest coins that cover zat and the fee bound, and the coins to hold back; None
    when they cannot."""
    ripe, free = transparent_coins()
    take, total = [], 0
    for c in ripe:
        take.append(c)
        total += coin_zat(c)
        if total >= zat + transparent_fee(len(take)):
            taken = {(t["txid"], t["vout"]) for t in take}
            return take, [{"txid": c["txid"], "vout": c["vout"]} for c in free if (c["txid"], c["vout"]) not in taken]
    return None


def source_address():
    """The Sapling address the faucet pays from: FAUCET_FROM, else the wallet's first Sapling address
    (the one -mnemonicfile restores)."""
    global _source
    if _source is None:
        if FAUCET_FROM:
            _source = FAUCET_FROM
        else:
            addrs = [a for a in rpc("z_listaddresses") if "sapling1" in a]
            if not addrs:
                raise RpcError("the faucet wallet has no Sapling address (restore it from the recovery phrase)")
            _source = addrs[0]
    return _source


ADDR_RE = re.compile(r"[0-9A-Za-z]{26,128}")


def classify(addr):
    """'transparent', 'post-quantum' (a TX_PQPKH address, FN-DSA-512 tqf… or SLH-DSA tqs…: validateaddress
    reports its pqscheme), 'Bonsai' (tqb…, pqscheme 3), 'multisig' (tqk…: validateaddress reports pqmultisig
    and no pqscheme) or 'sapling' as the node judges the address on its own network; else ValueError. A
    scheme this faucet does not know is not paid."""
    if not ADDR_RE.fullmatch(addr):
        raise ValueError("that is not an address")
    v = rpc("validateaddress", addr)
    if v.get("isvalid"):
        if "pqmultisig" in v:
            return "multisig"
        if "pqscheme" not in v:
            return "transparent"
        kind = {1: "post-quantum", 2: "post-quantum", 3: "Bonsai"}.get(v["pqscheme"])
        if kind is None:
            raise ValueError("this faucet does not know that kind of post-quantum address")
        return kind
    z = rpc("z_validateaddress", addr)
    if z.get("isvalid") and z.get("address_type", z.get("type")) == "sapling":
        return "sapling"
    raise ValueError(f"not a transparent, post-quantum or Sapling address of {NETWORK_NAME}")


def sweep_plan(below_zat=None):
    """The coins of SWEEP_FROM a sweep takes (at least SWEEP_MIN_CONF deep, not dust, not coinbase, not
    locked by anyone, below below_zat when given, the largest SWEEP_MAX_INPUTS), and the others it must
    keep the merge from taking (z_mergetoaddress takes every unlocked coin of an address, so they are
    locked around it)."""
    coins = rpc("listunspent", 0, 9999999, SWEEP_FROM, timeout=30)
    locked = {(c["txid"], c["vout"]) for c in rpc("listlockunspent", timeout=30)}

    def zat(c):
        return int(c["amountZat"]) if "amountZat" in c else round(float(c["amount"]) * 1e8)

    free = [c for c in coins if (c["txid"], c["vout"]) not in locked and not c.get("generated")]
    ripe = sorted((c for c in free if c.get("spendable", True) and int(c.get("confirmations", 0)) >= SWEEP_MIN_CONF
                   and zat(c) >= SWEEP_DUST_ZAT and (below_zat is None or zat(c) < below_zat)),
                  key=zat, reverse=True)[:SWEEP_MAX_INPUTS]
    taken = {(c["txid"], c["vout"]) for c in ripe}
    hold = [{"txid": c["txid"], "vout": c["vout"]} for c in free if (c["txid"], c["vout"]) not in taken]
    return ripe, sum(zat(c) for c in ripe), hold


def maybe_sweep(now=None):
    """testnet with SWEEP_FROM: merge the coins on those transparent addresses (the x402 API's payTo)
    that are SWEEP_MIN_CONF deep and not dust into the faucet's Sapling address (z_mergetoaddress, the
    node's fee, the senders revealed: they are this wallet's own). Nothing worth sweeping, or a sweep
    that would not cover its fee, is a quiet no-op. Returns the txid, or None when nothing was due."""
    global _last_sweep, _swept_total
    if MODE != "testnet" or not SWEEP_FROM:
        return None
    now = time.time() if now is None else now
    if now - _last_sweep < SWEEP_SECONDS:
        return None
    if not _lock.acquire(blocking=False):
        return None
    try:
        _last_sweep = now
        check_chain()
        if sapling_closed():
            # a merge into Sapling is a deposit, refused from the no-deposit height. Instead the small
            # payTo coins (each below one payment) are consolidated t to t into the first SWEEP_FROM address,
            # so that pay_transparent's 50 inputs cover a payment; payTo's coins otherwise stay where they are
            if _pending:
                return None
            ripe, total, hold = sweep_plan(below_zat=AMOUNT_ZAT)
            if len(ripe) < max(2, CONSOLIDATE_MIN_COINS) or total <= SWEEP_FEE_PER_ACTION_ZAT * (len(ripe) + 2):
                return None
            dest, policy, what = SWEEP_FROM[0], "AllowFullyTransparent", "consolidated"
        else:
            ripe, total, hold = sweep_plan()
            if not ripe or total < SWEEP_MIN_ZAT or total <= SWEEP_FEE_PER_ACTION_ZAT * (len(ripe) + 2):
                return None
            dest, policy, what = source_address(), "AllowRevealedSenders", "swept"
        # the coins the sweep must not take (too young, dust, beyond the limit) are locked for the
        # merge and unlocked after it; coins someone else locked are left as they are
        try:
            if hold:
                hold_coins(hold)
            r = rpc("z_mergetoaddress", SWEEP_FROM, dest, None, len(ripe), 0, "", policy, timeout=60)
            txid = wait_opid(r["opid"])
        finally:
            if hold:
                _unlock(hold, "by the sweep")
        zat = round(float(r.get("mergingTransparentValue", 0)) * 1e8)
        if what == "swept":
            _swept_total += zat
        log(f"{what} {zat / 1e8:.8f} YEC ({r.get('mergingUTXOs', len(ripe))} coins) from {', '.join(SWEEP_FROM)} into {dest} in {txid}")
        return txid
    finally:
        _lock.release()


SAPLING_CLOSED_MESSAGE = (
    "This faucet cannot pay Sapling addresses (ytestsapling1…) right now: from block {height} this test "
    "network no longer accepts deposits into Sapling (Sapling to Sapling still works), and the faucet's "
    "Sapling coins are too low for one more payment. Please paste a post-quantum address (tqf…/tqs…) or a "
    "transparent address from your wallet instead.")


def _pay_from(src, addr, kind, yec, minconf, policy):
    """z_sendmany and its operation, on every path (Sapling and transparent). Raises RpcError only when
    nothing was sent: the call itself refused (an RPC error answer), or the operation was cancelled or its
    coin selection found too little (OpFailed). Everything else is Unsettled: the call may have reached
    the node but no answer came; or, once the operation exists, any error while following it (a timeout,
    an RPC or transport error from z_getoperationstatus) or a failure after the transaction was built
    (CommitTransaction records it in the wallet before mempool acceptance, so it may be rebroadcast)."""
    try:
        r = rpc("z_sendmany", src, [{"address": addr, "amount": f"{yec:.8f}"}], minconf, None, policy)
    except RpcError:
        raise
    except Exception as e:  # a transport error: the node may have taken the call
        raise Unsettled(f"z_sendmany from {src}: {e}") from e
    opid = r if isinstance(r, str) else r.get("opid")
    try:
        txid = wait_opid(opid, timeout=OP_TIMEOUT_SECONDS)
    except Unsettled:
        raise
    except OpFailed as e:
        if e.nothing_sent or selection_failure(e):
            raise
        raise Unsettled(f"z_sendmany from {src} failed after it was built: {e}", opid) from e
    except Exception as e:  # RpcError or transport error while the operation may run
        raise Unsettled(f"z_sendmany from {src}: following {opid}: {e}", opid) from e
    log(f"paid {yec} YEC ({kind}) from {src} in {txid}")
    return txid


# Coins held back around a transparent payment whose outcome was unknown: {"opid", "hold", "since"}. While
# any is pending, no other transparent payment or consolidation is made (they could pick the same coins).
_pending = []


def settle_pending(now=None):
    """Unlock the coins held back for an unknown-outcome payment once its operation is final, the node no
    longer knows it (a restart), or after PENDING_UNLOCK_SECONDS."""
    now = time.time() if now is None else now
    for p in list(_pending):
        done = now - p["since"] > PENDING_UNLOCK_SECONDS or p["opid"] is None and now - p["since"] > OP_TIMEOUT_SECONDS
        if not done and p["opid"] is not None:
            st = rpc("z_getoperationstatus", [p["opid"]], timeout=30)
            done = not st or st[0].get("status") in ("success", "failed", "cancelled")
        if done and (not p["hold"] or _unlock(p["hold"], "for an unsettled payment")):
            _pending.remove(p)
            log(f"settled the held-back coins of operation {p['opid']}")


def pay_transparent(addr, kind, zat):
    """From no-deposit on: pay a transparent or post-quantum recipient from the wallet's transparent
    coins (z_sendmany ANY_TADDR, the coins of transparent_plan, the others locked around it; the change
    goes to a transparent address of the wallet, which ANY_TADDR spends again). None when nothing was sent
    and Sapling may pay instead: the coins cannot cover it, the node's selection found too little, or the
    operation was cancelled. Any other failure raises (Unsettled when the outcome is unknown; then the
    held-back coins stay locked until settle_pending)."""
    if _pending:
        return None
    plan = transparent_plan(zat)
    if plan is None:
        return None
    _take, hold = plan
    keep_locked = False
    try:
        if hold:
            hold_coins(hold)
        try:
            return _pay_from("ANY_TADDR", addr, kind, zat / 1e8, SWEEP_MIN_CONF, "AllowFullyTransparent")
        except OpFailed as e:   # _pay_from raises it only when nothing was sent
            log(f"transparent payment not made, paying from Sapling instead: {e}")
            return None
        except Unsettled as e:
            if e.opid is not None or hold:
                _pending.append({"opid": e.opid, "hold": hold, "since": time.time()})
                keep_locked = True
            raise
        except RpcError as e:
            if selection_failure(e):
                log(f"transparent payment not made, paying from Sapling instead: {e}")
                return None
            raise
    finally:
        if hold and not keep_locked:
            _unlock(hold, "from a payment")


def check_feature(kind, info):
    """Before anything is paid: a Bonsai or multisig address needs the node's word (getblockchaininfo.pqfeatures,
    nextblock) that its coins can be used in the next block, else the plain-language refusal, which names the
    height. No object (a node before beta7) or no entry (a network without the feature) = not available."""
    if kind not in PQ_FEATURES:
        return
    key, name = PQ_FEATURES[kind]
    feature = (info.get("pqfeatures") or {}).get(key)
    if not feature:
        raise Refused(f"This faucet cannot pay {name}: they are not available on this test network. "
                      "Please paste another address from your wallet instead.")
    if feature.get("nextblock") is not True:
        raise Refused(f"This faucet cannot pay {name} yet: this test network uses them from block "
                      f"{feature.get('useheight')}. Please come back then, or paste another address from your wallet.")


def check_payable(kind):
    """From no-deposit on, before the request takes the rate-limit slot: a Sapling recipient needs the
    Sapling address to cover one payment, else the plain-language refusal."""
    if sapling_closed() and kind == "sapling" and private_balance(source_address()) < AMOUNT_ZAT / 1e8 + 0.001:
        raise Refused(SAPLING_CLOSED_MESSAGE.format(height=_probe["sapling_nd_height"]))


def testnet_pay(addr, kind, zat):
    """z_sendmany from the faucet's Sapling address; shields the wallet's coinbase first when short.
    From the Sapling no-deposit height nothing is shielded or swept into Sapling: a transparent or
    post-quantum recipient is paid from the wallet's transparent coins (pay_transparent) when they cover
    it, else from the Sapling address; a Sapling recipient only from the Sapling address (vb > 0: a
    withdrawal, valid), refused in plain words when it is too low (check_payable)."""
    src = source_address()
    yec = zat / 1e8
    need = yec + 0.001
    # a post-quantum recipient is a transparent (TX_PQPKH) output, revealed like a t-address
    policy = "FullPrivacy" if kind == "sapling" else "AllowRevealedRecipients"
    if not sapling_closed():
        try:
            ensure_private(src, need)
        except Unsettled as e:   # a shield whose outcome is unknown: nothing was paid yet
            raise RpcError(f"shielding: {e}") from e
        return _pay_from(src, addr, kind, yec, 1, policy)
    if kind != "sapling":
        txid = pay_transparent(addr, kind, zat)
        if txid:
            return txid
    if private_balance(src) >= need:
        return _pay_from(src, addr, kind, yec, 1, policy)
    if kind == "sapling":
        raise Refused(SAPLING_CLOSED_MESSAGE.format(height=_probe["sapling_nd_height"]))
    raise RpcError("short: neither the transparent coins nor the Sapling address can cover a payment (Sapling "
                   "no-deposit is in force: fund the faucet at a transparent address of its wallet, or Sapling to Sapling)")


class H(http.server.BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="text/plain; charset=utf-8", extra=()):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if MODE == "regtest":   # the kind demo's wallet may run on another origin; a testnet faucet answers its own page only
            self.send_header("Access-Control-Allow-Origin", "*")
        for k, v in extra:
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj), "application/json")

    def _file(self, path, ctype):
        size = os.path.getsize(path)
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(size))
        if MODE == "regtest":   # the kind demo's wallet may run on another origin; a testnet faucet answers its own page only
            self.send_header("Access-Control-Allow-Origin", "*")
        if ctype.startswith("text/html"):
            self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'")
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(path, "rb") as f:
            while chunk := f.read(1 << 20):
                self.wfile.write(chunk)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        _counters["requests"] += 1
        u = urllib.parse.urlparse(self.path)
        path = u.path
        if path == PREFIX:
            return self._send(301, "", extra=[("Location", PREFIX + "/")])
        if path.startswith(PREFIX + "/"):
            path = path[len(PREFIX):]
        q = urllib.parse.parse_qs(u.query)
        if MODE == "testnet":
            try:
                return self.testnet_route(path, q)
            except (ValueError, KeyError) as e:
                _counters["errors"] += 1
                return self._send(400, f"{e}")
            except Refused as e:
                _counters["refused"] += 1
                return self._send(409, f"{e}")
            except Exception as e:  # noqa: BLE001
                # the node's error stays in the log; the caller gets a generic answer
                _counters["errors"] += 1
                log(f"error on {path}: {e}")
                return self._send(503 if isinstance(e, RpcError) else 500, "the faucet cannot pay right now; try again later")
        try:
            return self.route(path, q)
        except (RpcError, ValueError, KeyError) as e:
            _counters["errors"] += 1
            return self._send(400 if isinstance(e, (ValueError, KeyError)) else 500, f"{e}")
        except Exception as e:  # noqa: BLE001
            _counters["errors"] += 1
            return self._send(500, f"{e}")

    def route(self, path, q):
        global _last_act
        if path in ("/", "/index.html"):
            return self._file(os.path.join(HERE, "index.html"), "text/html; charset=utf-8")
        if path == "/app.js":
            return self._file(os.path.join(HERE, "app.js"), "text/javascript; charset=utf-8")
        if path.startswith("/params/") and PARAMS_ENABLED:
            p = param_path(path[len("/params/"):])
            if p is None:
                return self._send(404, "not found")
            name = os.path.basename(p)
            if not os.path.isfile(p):
                return self._send(404, f"{name} missing: the init container has not fetched it yet")
            return self._file(p, "application/octet-stream")
        if path == "/info":
            if _probe["height"] is None:
                probe()
            return self._json(200, {"regtest": True, "tip": _probe["height"], "mempool": _probe["mempool"],
                                    "nodeAddress": self._node_addr(),
                                    "rateSeconds": RATE_SECONDS, "walletUrl": WALLET_URL,
                                    "params": [n for n in PARAM_FILES if os.path.isfile(os.path.join(PARAMS_DIR, n))]})
        if path == "/metrics":
            return self._metrics()
        if path == "/address":
            return self._send(200, rpc("getnewaddress"))
        if path not in ("/send", "/fund", "/fund_t", "/mine", "/reorg"):
            return self._send(404, "not found")
        # the arguments are checked before the rate slot is taken, so a typo does not cost 5 s
        addr = memo = None
        zat = 0
        if path in ("/send", "/fund", "/fund_t"):
            addr = q["addr"][0].strip()
            zat = int(q.get("zat", ["200000000"])[0])
            if not 0 < zat <= 100_000_000_000:
                return self._send(400, "zat must be 1..1000 YEC")
            memo = q.get("memo", [None])[0]
            if path == "/fund" and not addr.startswith("yregtestsapling1"):
                return self._send(400, "a regtest Sapling address, please")
            if path != "/fund" and not addr.startswith("yregtestsapling1") and not (addr.startswith("sm") or addr.startswith("s1") or addr.startswith("t")):
                return self._send(400, "a regtest address, please (sm…/s1… public or yregtestsapling1… private)")
        if path == "/reorg" and q.get("depth", [None])[0] is None and q.get("height", [None])[0] is None:
            return self._send(400, "depth or height, please")
        # the acting routes: one at a time, one per RATE_SECONDS
        if not _lock.acquire(blocking=False):
            _counters["limited"] += 1
            return self._send(429, "busy: another request is in flight", extra=[("Retry-After", str(int(RATE_SECONDS)))])
        try:
            wait = RATE_SECONDS - (time.time() - _last_act)
            if wait > 0:
                _counters["limited"] += 1
                return self._send(429, f"one request per {RATE_SECONDS:g} s: retry in {wait:.1f} s", extra=[("Retry-After", str(int(wait) + 1))])
            _last_act = time.time()
            _counters["acts"] += 1
            if path == "/mine":
                n = min(max(int(q.get("n", ["1"])[0]), 1), 10)
                hashes = rpc("generate", n)
                _probe["height"] = int(rpc("getblockcount"))
                return self._json(200, {"mined": n, "tip": _probe["height"], "blocks": hashes})
            if path == "/reorg":
                return self._json(200, reorg(depth=q.get("depth", [None])[0], height=q.get("height", [None])[0]))
            if path == "/fund_t" or (path == "/send" and not addr.startswith("yregtestsapling1")):
                return self._send(200, fund_t(addr, zat))
            return self._send(200, fund(addr, zat, memo))
        finally:
            _lock.release()

    def _metrics(self):
        lines = ["# TYPE faucet_requests_total counter"]
        lines += [f'faucet_requests_total{{kind="{k}"}} {v}' for k, v in _counters.items()]
        lines += ["# TYPE faucet_node_up gauge", f"faucet_node_up {_probe['ok']}"]
        if _probe["height"] is not None:
            lines += ["# TYPE faucet_node_height gauge", f"faucet_node_height {_probe['height']}",
                      "# TYPE faucet_node_rpc_seconds gauge", f"faucet_node_rpc_seconds {_probe['seconds']:.4f}",
                      "# TYPE faucet_node_mempool_size gauge", f"faucet_node_mempool_size {_probe['mempool'] or 0}"]
        if MODE == "testnet":
            now = time.time()
            lines += ["# TYPE faucet_chain_ok gauge", f"faucet_chain_ok {_probe['chain_ok']}",
                      "# TYPE faucet_paid_zat_total counter", f"faucet_paid_zat_total {_paid_total}",
                      "# TYPE faucet_paid_zat_24h gauge", f"faucet_paid_zat_24h {_cap.total(now)}",
                      "# TYPE faucet_daily_cap_zat gauge", f"faucet_daily_cap_zat {DAILY_CAP_ZAT}",
                      "# TYPE faucet_amount_zat gauge", f"faucet_amount_zat {AMOUNT_ZAT}",
                      "# TYPE faucet_swept_zat_total counter", f"faucet_swept_zat_total {_swept_total}",
                      "# TYPE faucet_sapling_no_deposit gauge", f"faucet_sapling_no_deposit {_probe['sapling_closed']}"]
            if _probe["balance"] is not None:
                lines += ["# TYPE faucet_balance_zat gauge", f"faucet_balance_zat {_probe['balance']}"]
            if _probe["sapling_closed"] and _probe["t_balance"] is not None:
                lines += ["# TYPE faucet_transparent_payable_zat gauge", f"faucet_transparent_payable_zat {_probe['t_balance']}"]
        return self._send(200, "\n".join(lines) + "\n", "text/plain; version=0.0.4")

    def testnet_route(self, path, q):
        """The testnet routes: the page, /info, /challenge, /send, /metrics, /params/ (PARAMS_ENABLED)."""
        global _last_act, _paid_total
        if path in ("/", "/index.html"):
            return self._file(os.path.join(HERE, "testnet.html"), "text/html; charset=utf-8")
        if path == "/testnet.js":
            return self._file(os.path.join(HERE, "testnet.js"), "text/javascript; charset=utf-8")
        if path.startswith("/params/") and PARAMS_ENABLED:
            p = param_path(path[len("/params/"):])
            if p is None or not os.path.isfile(p):
                return self._send(404, "not found")
            return self._file(p, "application/octet-stream")
        if path == "/metrics":
            return self._metrics()
        if path == "/info":
            if _probe["height"] is None or _probe["balance"] is None or (_probe["sapling_closed"] and _probe["t_balance"] is None):
                probe()
            sapling_ok = (_probe["balance"] or 0) >= AMOUNT_ZAT + (100000 if _probe["sapling_closed"] else 0)
            any_ok = sapling_ok or (bool(_probe["sapling_closed"]) and (_probe["t_balance"] or 0) >= AMOUNT_ZAT)
            return self._json(200, {"mode": "testnet", "network": NETWORK_NAME, "tip": _probe["height"],
                                    "amountZat": AMOUNT_ZAT, "powBits": POW_BITS,
                                    "perIp": {"limit": PER_IP_LIMIT, "windowSeconds": PER_IP_WINDOW},
                                    "perAddress": {"limit": PER_ADDR_LIMIT, "windowSeconds": PER_ADDR_WINDOW},
                                    "available": bool(_probe["chain_ok"]) and any_ok,
                                    "saplingAvailable": bool(_probe["chain_ok"]) and sapling_ok,
                                    "saplingNoDeposit": {"height": _probe["sapling_nd_height"],
                                                         "active": bool(_probe["sapling_closed"])},
                                    "params": PARAMS_ENABLED})
        if path == "/challenge":
            return self._json(200, {"challenge": new_challenge() if POW_BITS > 0 else "", "bits": POW_BITS})
        if path != "/send":
            return self._send(404, "not found")
        if self.command != "GET":
            return self._send(405, "GET only")
        now = time.time()
        ip = client_key(self.client_address[0], self.headers.get("X-Forwarded-For"))
        wait = _ip_windows.retry_after(ip, now)
        if wait:
            _counters["limited"] += 1
            return self._send(429, f"this network address was paid recently: retry in {wait // 3600} h {wait % 3600 // 60} min",
                              extra=[("Retry-After", str(wait))])
        addr = q["addr"][0].strip()
        if not ADDR_RE.fullmatch(addr):
            raise ValueError("that is not an address")
        wait = _addr_windows.retry_after(addr, now)
        if wait:
            _counters["limited"] += 1
            return self._send(429, f"that address was paid recently: retry in {wait // 3600} h {wait % 3600 // 60} min",
                              extra=[("Retry-After", str(wait))])
        why = check_pow(q.get("challenge", [""])[0], q.get("nonce", [""])[0], now=now)
        if why:
            return self._send(403, why)
        if not _cap.allows(AMOUNT_ZAT, now):
            _counters["limited"] += 1
            return self._send(429, "the faucet has paid its daily amount; try again tomorrow", extra=[("Retry-After", "3600")])
        if not _lock.acquire(blocking=False):
            _counters["limited"] += 1
            return self._send(429, "busy: another payment is in flight", extra=[("Retry-After", str(max(1, int(RATE_SECONDS))))])
        try:
            wait = RATE_SECONDS - (time.time() - _last_act)
            if wait > 0:
                _counters["limited"] += 1
                return self._send(429, f"retry in {wait:.0f} s", extra=[("Retry-After", str(int(wait) + 1))])
            chain = check_chain()
            kind = classify(addr)
            check_feature(kind, chain)
            check_payable(kind)
            _last_act = time.time()
            _counters["acts"] += 1
            try:
                txid = testnet_pay(addr, kind, AMOUNT_ZAT)
            except Unsettled as e:
                txid = None
                log(f"payment to {addr} unsettled, counted as paid: {e}")
            now = time.time()
            _ip_windows.record(ip, now)
            _addr_windows.record(addr, now)
            _cap.record(AMOUNT_ZAT, now)
            _paid_total += AMOUNT_ZAT
            if txid is None:
                _counters["unsettled"] += 1
                return self._json(202, {"status": "unknown", "amountZat": AMOUNT_ZAT, "kind": kind,
                                        "message": "The payment was handed to the node, but its outcome is not known yet. "
                                                   "Check your wallet in a few minutes; this request counts against the limits."})
            return self._json(200, {"txid": txid, "amountZat": AMOUNT_ZAT, "kind": kind})
        finally:
            _lock.release()

    _node_t = None

    def _node_addr(self):
        if H._node_t is None:
            H._node_t = rpc("getnewaddress")
        return H._node_t

    def log_message(self, fmt, *a):
        log(fmt % a)


if __name__ == "__main__":
    if MODE == "testnet":
        load_stale()   # before any payment or sweep can rewrite HELD_FILE
    threading.Thread(target=prober, daemon=True).start()
    if MODE == "testnet":
        log(f"listening on :{PORT} (node {RPC_URL}, {NETWORK_NAME}, {AMOUNT_ZAT} zat a payment, "
            f"{PER_IP_LIMIT}/IP and {PER_ADDR_LIMIT}/address per window, cap {DAILY_CAP_ZAT} zat/24 h, pow {POW_BITS} bits) — TESTNET")
    else:
        log(f"listening on :{PORT} (node {RPC_URL}, params {PARAMS_DIR}, one act per {RATE_SECONDS:g} s) — REGTEST ONLY")
    http.server.ThreadingHTTPServer(("", PORT), H).serve_forever()
