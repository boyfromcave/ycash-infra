# Copyright (c) 2026 The Ycash developers
# Distributed under the MIT software license, see the accompanying
# file COPYING or https://www.opensource.org/licenses/mit-license.php .
"""Offline tests for images/faucet/faucet.py: the testnet mode's limits, challenge and routes against a
stand-in node (a JSON-RPC server in this process), and that the regtest mode keeps its routes.

Run: python3 -I -m unittest discover -s images/faucet/tests -v
"""

import hashlib
import http.server
import json
import os
import socket
import subprocess
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
FAUCET = os.path.join(os.path.dirname(HERE), "faucet.py")
TADDR = "smTestTransparentAddress1234567890"
ZADDR = "ytestsapling1" + "q" * 60
SOURCE = "ytestsapling1" + "s" * 60
PQ_FALCON = "tqf" + "F" * 50          # FN-DSA-512 (pqscheme 2)
PQ_SLH = "tqs" + "S" * 50             # SLH-DSA-SHA2-128s (pqscheme 1)


def validate(addr):
    """validateaddress as the post-quantum node line answers it: a PQ address is a valid transparent one
    that also reports its pqscheme."""
    if addr.startswith("tqf"):
        return {"isvalid": True, "pqscheme": 2, "pqschemename": "FN-DSA-512"}
    if addr.startswith("tqs"):
        return {"isvalid": True, "pqscheme": 1, "pqschemename": "SLH-DSA-SHA2-128s"}
    return {"isvalid": addr.startswith("sm")}


class Node:
    """A stand-in ycashd: the RPCs the faucet calls, with a switchable chain."""

    def __init__(self):
        self.chain = "test"
        self.profile = "fast"
        self.withdraw_only = None          # getblockchaininfo.saplingWithdrawOnly, when the network has the height
        self.balances = {}                 # z_getbalance per address (default 50 YEC)
        self.blocks = 600000               # getblockchaininfo.blocks
        self.fail_any_taddr = False        # z_sendmany ANY_TADDR's operation fails
        self.locked = []                   # lockunspent's current set
        self.calls = []
        # payTo's coins (listunspent): one 50 YEC payment, 3 deep
        self.utxos = [{"txid": "aa" * 32, "vout": 0, "address": TADDR, "amount": 50.0, "amountZat": 5000000000,
                       "confirmations": 3, "spendable": True}]
        node = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                m, p = req["method"], req["params"]
                node.calls.append((m, p))
                res = {
                    "getblockcount": 600000,
                    "getrawmempool": [],
                    "getblockchaininfo": dict({"chain": node.chain, "testnetprofile": node.profile},
                                              blocks=node.blocks,
                                              **({"saplingWithdrawOnly": node.withdraw_only} if node.withdraw_only else {})),
                    "z_listaddresses": [SOURCE],
                    "z_getbalance": node.balances.get(p[0], 50.0) if m == "z_getbalance" else None,
                    "validateaddress": validate(str(p[0])) if p else None,
                    "z_validateaddress": {"isvalid": str(p[0]).startswith("ytestsapling1"), "address_type": "sapling"} if p else None,
                    "z_sendmany": ("opid-fail" if node.fail_any_taddr and p and p[0] == "ANY_TADDR" else "opid-1") if m == "z_sendmany" else None,
                    "z_getoperationstatus": ([{"status": "failed", "error": {"message": "tx too large"}}] if p and p[0] == ["opid-fail"]
                                             else [{"status": "success", "result": {"txid": "ab" * 32}}]) if m == "z_getoperationstatus" else None,
                    "generate": ["00" * 32],
                    "getnewaddress": TADDR,
                    "z_mergetoaddress": {"opid": "opid-2", "mergingTransparentValue": 50.0},
                    "listunspent": [u for u in node.utxos if u["confirmations"] >= p[0]] if m == "listunspent" else None,
                    "listlockunspent": list(node.locked),
                    "lockunspent": node.lock(p) if m == "lockunspent" else None,
                }.get(m)
                body = json.dumps({"result": res, "error": None if m in node.known else {"message": f"{m}?"}, "id": req["id"]}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        self.known = {"getblockcount", "getrawmempool", "getblockchaininfo", "z_listaddresses", "z_getbalance",
                      "validateaddress", "z_validateaddress", "z_sendmany", "z_getoperationstatus", "generate", "getnewaddress", "z_mergetoaddress",
                      "listunspent", "listlockunspent", "lockunspent"}
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}/"

    def lock(self, p):
        unlock, coins = p
        if unlock:
            self.locked = [c for c in self.locked if c not in coins]
        else:
            self.locked += coins
        return True

    def sends(self):
        return [p for m, p in self.calls if m == "z_sendmany"]


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Faucet:
    def __init__(self, node, **env):
        self.port = free_port()
        e = {"PATH": os.environ.get("PATH", ""), "RPC_URL": node.url, "RPC_PASSWORD": "x", "PORT": str(self.port),
             "RATE_SECONDS": "0"}
        e.update({k: str(v) for k, v in env.items()})
        self.proc = subprocess.Popen([sys.executable, "-I", FAUCET], env=e, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(100):
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=0.2):
                    break
            except OSError:
                time.sleep(0.05)

    def get(self, path, xff=None):
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}")
        if xff:
            req.add_header("X-Forwarded-For", xff)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, r.read().decode()
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode()

    def stop(self):
        self.proc.terminate()
        self.proc.wait(timeout=10)


def load_module(**env):
    """faucet.py imported with the given environment (its settings are read at import)."""
    import importlib.util
    old = dict(os.environ)
    os.environ.update({k: str(v) for k, v in env.items()})
    try:
        spec = importlib.util.spec_from_file_location("faucet_under_test", FAUCET)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod
    finally:
        os.environ.clear()
        os.environ.update(old)


class Units(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.F = load_module(FAUCET_MODE="testnet", TRUSTED_PROXY_HOPS="1")

    def test_windows(self):
        w = self.F.Windows(2, 100)
        self.assertEqual(w.retry_after("a", 0), 0)
        w.record("a", 0)
        w.record("a", 10)
        self.assertEqual(w.retry_after("a", 50), 51)
        self.assertEqual(w.retry_after("b", 50), 0)
        self.assertEqual(w.retry_after("a", 100.5), 0)

    def test_cap(self):
        c = self.F.Cap(300, window=100)
        self.assertTrue(c.allows(100, 0))
        c.record(200, 0)
        self.assertTrue(c.allows(100, 1))
        self.assertFalse(c.allows(101, 1))
        self.assertTrue(c.allows(300, 100))

    def test_client_key(self):
        k = self.F.client_key
        self.assertEqual(k("10.0.0.5", "203.0.113.9"), "203.0.113.9")
        self.assertEqual(k("10.0.0.5", "1.2.3.4, 203.0.113.9"), "203.0.113.9")   # only the gateway's entry counts
        self.assertEqual(k("10.0.0.5", None), "10.0.0.5")
        self.assertEqual(k("10.0.0.5", "203.0.113.9", hops=0), "10.0.0.5")
        self.assertEqual(k("10.0.0.5", "2001:db8:1:2:3:4:5:6"), "2001:db8:1:2::/64")
        self.assertEqual(k("10.0.0.5", "::ffff:198.51.100.7"), "198.51.100.7")

    def test_leading_zero_bits(self):
        self.assertEqual(self.F.leading_zero_bits(b"\x00\x00\x80"), 16)
        self.assertEqual(self.F.leading_zero_bits(b"\x00\x0f"), 12)
        self.assertEqual(self.F.leading_zero_bits(b"\xff"), 0)

    def test_pow(self):
        F = self.F
        now = time.time()
        ch = F.new_challenge(now)
        nonce = next(str(n) for n in range(1 << 20)
                     if F.leading_zero_bits(hashlib.sha256(f"{ch}:{n}".encode()).digest()) >= 8)
        self.assertIsNone(F.check_pow(ch, nonce, bits=0))
        self.assertIn("used", F.check_pow(ch, nonce, bits=8, now=now) or "used")   # first use passes ...
        self.assertIn("used", F.check_pow(ch, nonce, bits=8, now=now))            # ... the second is refused
        ch2 = F.new_challenge(now)
        self.assertIn("unknown", F.check_pow(ch2[:-1] + ("0" if ch2[-1] != "0" else "1"), "1", bits=8, now=now))
        self.assertIn("expired", F.check_pow(F.new_challenge(now - 1000), "1", bits=8, now=now))
        self.assertIsNotNone(F.check_pow(ch2, "x" * 40, bits=8, now=now))


class Sweep(unittest.TestCase):
    """The sweep's coin rules in-process (maybe_sweep with a stand-in rpc): depth, dust, fee, locks."""

    def setUp(self):
        self.F = load_module(FAUCET_MODE="testnet", SWEEP_FROM=TADDR, SWEEP_SECONDS="0", SWEEP_MIN_ZAT="20000")
        self.calls, self.coins, self.locked = [], [], []
        self.F.check_chain = lambda: None
        self.F.source_address = lambda: SOURCE
        self.F.wait_opid = lambda opid: "cd" * 32
        self.F.log = lambda msg: self.calls.append(("log", msg))

        def rpc(method, *params, timeout=None):
            self.calls.append((method, params))
            if method == "listunspent":
                return [c for c in self.coins if c["confirmations"] >= params[0]]
            return {"listlockunspent": self.locked, "lockunspent": True,
                    "z_mergetoaddress": {"opid": "opid-3", "mergingTransparentValue": 0.1, "mergingUTXOs": 1}}[method]
        self.F.rpc = rpc

    def coin(self, n, zat, conf):
        c = {"txid": f"{n:064x}", "vout": 0, "address": TADDR, "amount": zat / 1e8, "amountZat": zat, "confirmations": conf, "spendable": True}
        self.coins.append(c)
        return {"txid": c["txid"], "vout": 0}

    def merges(self):
        return [p for m, p in self.calls if m == "z_mergetoaddress"]

    def test_only_coins_two_deep_and_not_dust_are_swept_the_rest_locked_around_the_merge(self):
        self.coin(1, 10000000, 2)                      # 0.1 YEC, 2 deep: swept
        young = self.coin(2, 10000000, 1)              # 1 deep: the facilitator may still observe it
        unconf = self.coin(3, 10000000, 0)             # in the mempool
        dust = [self.coin(10 + i, 546, 50) for i in range(60)]   # dust on the public payTo
        self.assertEqual(self.F.maybe_sweep(), "cd" * 32)
        held = [young, unconf] + dust
        locks = [(m, p) for m, p in self.calls if m == "lockunspent"]
        self.assertEqual(len(locks), 2)
        self.assertEqual(locks[0][1][0], False)
        self.assertEqual(sorted(map(str, locks[0][1][1])), sorted(map(str, held)))
        self.assertEqual(locks[1][1], (True, locks[0][1][1]))   # the same coins unlocked after
        (merge,) = self.merges()
        self.assertEqual(merge[3], 1)                  # exactly the one coin it may take
        order = [m for m, _ in self.calls if m in ("lockunspent", "z_mergetoaddress")]
        self.assertEqual(order, ["lockunspent", "z_mergetoaddress", "lockunspent"])

    def test_dust_alone_is_a_quiet_no_op(self):
        for i in range(200):
            self.coin(i, 4999, 10)
        self.assertIsNone(self.F.maybe_sweep())
        self.assertEqual(self.merges(), [])
        self.assertNotIn("lockunspent", [m for m, _ in self.calls])
        self.assertFalse([c for c in self.calls if c[0] == "log"], "a no-op logs nothing")

    def test_a_sweep_that_would_not_cover_its_fee_is_a_quiet_no_op(self):
        self.F.SWEEP_MIN_ZAT = 1
        self.coin(1, 6000, 5)                          # above the dust floor, below a merge's fee bound (20,000 for two inputs)
        self.coin(2, 6000, 5)
        self.assertIsNone(self.F.maybe_sweep())
        self.assertEqual(self.merges(), [])
        self.assertFalse([c for c in self.calls if c[0] == "log"])
        self.coin(3, 20000, 5)                         # 32,000 > 25,000 for three inputs
        self.assertEqual(self.F.maybe_sweep(), "cd" * 32)

    def test_young_coins_alone_are_not_swept_and_the_depth_is_a_setting(self):
        self.coin(1, 100000000, 1)
        self.assertIsNone(self.F.maybe_sweep())
        self.assertEqual(self.merges(), [])
        self.F.SWEEP_MIN_CONF = 1
        self.assertEqual(self.F.maybe_sweep(), "cd" * 32)

    def test_coins_locked_by_someone_else_are_left_locked(self):
        self.coin(1, 10000000, 5)
        other = self.coin(2, 10000000, 0)
        self.locked = [other]
        self.F.maybe_sweep()
        self.assertNotIn(True, [p[0] for m, p in self.calls if m == "lockunspent"] or [None])
        self.assertEqual([m for m, _ in self.calls if m == "lockunspent"], [])

    def test_at_most_fifty_largest_first(self):
        for i in range(70):
            self.coin(i, 100000 + i, 5)
        self.F.maybe_sweep()
        (merge,) = self.merges()
        self.assertEqual(merge[3], 50)
        (lock, _unlock) = [p for m, p in self.calls if m == "lockunspent"]
        self.assertEqual(sorted(int(c["txid"], 16) for c in lock[1]), list(range(20)))   # the 20 smallest held back

    def test_no_sweep_into_sapling_once_withdraw_only(self):
        self.coin(1, 10000000, 5)
        self.F._probe["sapling_closed"] = 1
        self.assertIsNone(self.F.maybe_sweep())
        self.assertEqual(self.merges(), [])
        self.assertNotIn("listunspent", [m for m, _ in self.calls])

    def test_unlocks_even_when_the_merge_fails(self):
        self.coin(1, 10000000, 5)
        self.coin(2, 10000000, 1)
        rpc = self.F.rpc

        def failing(method, *params, timeout=None):
            if method == "z_mergetoaddress":
                self.calls.append((method, params))
                raise self.F.RpcError("z_mergetoaddress: boom")
            return rpc(method, *params, timeout=timeout)
        self.F.rpc = failing
        with self.assertRaises(self.F.RpcError):
            self.F.maybe_sweep()
        self.assertEqual([p[0] for m, p in self.calls if m == "lockunspent"], [False, True])


class Testnet(unittest.TestCase):
    def setUp(self):
        self.node = Node()

    def tearDown(self):
        self.node.srv.shutdown()

    def start(self, **env):
        f = Faucet(self.node, FAUCET_MODE="testnet", FAUCET_PROFILE="fast", AMOUNT_ZAT=100000000, **env)
        self.addCleanup(f.stop)
        return f

    def test_pays_and_limits_per_ip_and_address(self):
        f = self.start()
        code, body = f.get(f"/send?addr={TADDR}", xff="203.0.113.1")
        self.assertEqual(code, 200, body)
        self.assertEqual(json.loads(body)["kind"], "transparent")
        (src, outs, _minconf, _fee, policy), = self.node.sends()
        self.assertEqual((src, outs, policy), (SOURCE, [{"address": TADDR, "amount": "1.00000000"}], "AllowRevealedRecipients"))
        self.assertEqual(f.get(f"/send?addr={ZADDR}", xff="203.0.113.1")[0], 429)      # same IP
        self.assertEqual(f.get(f"/send?addr={TADDR}", xff="203.0.113.2")[0], 429)      # same address
        code, body = f.get(f"/send?addr={ZADDR}", xff="203.0.113.2")
        self.assertEqual(code, 200, body)
        self.assertEqual(self.node.sends()[1][4], "FullPrivacy")

    def test_pays_post_quantum_addresses(self):
        f = self.start()
        for i, addr in enumerate((PQ_FALCON, PQ_SLH)):
            code, body = f.get(f"/send?addr={addr}", xff=f"203.0.113.{10 + i}")
            self.assertEqual(code, 200, body)
            self.assertEqual(json.loads(body)["kind"], "post-quantum")
            src, outs, _minconf, _fee, policy = self.node.sends()[i]
            # a TX_PQPKH output is transparent: revealed, as for a t-address
            self.assertEqual((src, outs, policy), (SOURCE, [{"address": addr, "amount": "1.00000000"}], "AllowRevealedRecipients"))

    def test_daily_cap(self):
        f = self.start(DAILY_CAP_ZAT=200000000)
        for i in range(2):
            self.assertEqual(f.get(f"/send?addr={TADDR}{i}", xff=f"198.51.100.{i}")[0], 200)
        code, body = f.get(f"/send?addr={TADDR}9", xff="198.51.100.9")
        self.assertEqual(code, 429)
        self.assertIn("daily", body)

    def test_refuses_another_chain_or_profile(self):
        f = self.start()
        self.node.chain = "main"
        self.assertEqual(f.get(f"/send?addr={TADDR}", xff="192.0.2.1")[0], 503)
        self.node.chain, self.node.profile = "test", "slow"
        self.assertEqual(f.get(f"/send?addr={TADDR}", xff="192.0.2.2")[0], 503)
        self.assertEqual(self.node.sends(), [])

    def test_refuses_bad_addresses(self):
        f = self.start()
        self.assertEqual(f.get("/send?addr=not-an-address", xff="192.0.2.3")[0], 400)
        code, body = f.get("/send?addr=" + "x" * 40, xff="192.0.2.4")
        self.assertEqual(code, 400)
        self.assertEqual(self.node.sends(), [])

    def test_regtest_routes_are_gone(self):
        f = self.start()
        for path in ("/mine?n=1", "/reorg?depth=1", "/address", f"/fund?addr={ZADDR}", f"/fund_t?addr={TADDR}",
                     "/params/sapling-spend.params", "/faucet/mine"):
            self.assertEqual(f.get(path)[0], 404, path)
        self.assertNotIn("generate", [m for m, _ in self.node.calls])

    def test_pow(self):
        f = self.start(POW_BITS=8)
        self.assertEqual(f.get(f"/send?addr={TADDR}", xff="192.0.2.5")[0], 403)
        ch = json.loads(f.get("/challenge")[1])["challenge"]
        nonce = next(str(n) for n in range(1 << 20)
                     if hashlib.sha256(f"{ch}:{n}".encode()).digest()[0] == 0)
        code, body = f.get(f"/send?addr={TADDR}&challenge={ch}&nonce={nonce}", xff="192.0.2.5")
        self.assertEqual(code, 200, body)

    def test_info_page_and_metrics(self):
        f = self.start()
        info = json.loads(f.get("/info")[1])
        self.assertEqual((info["mode"], info["amountZat"], info["params"]), ("testnet", 100000000, False))
        code, page = f.get("/")
        self.assertEqual(code, 200)
        self.assertIn("TESTNET", page)
        self.assertNotIn("Mine", page)
        for _ in range(50):
            metrics = f.get("/metrics")[1]
            if "faucet_balance_zat" in metrics:
                break
            time.sleep(0.1)
        self.assertIn("faucet_balance_zat 5000000000", metrics)
        self.assertIn("faucet_chain_ok 1", metrics)


    def wait_for(self, method, arg=None, seconds=5):
        for _ in range(int(seconds * 20)):
            if any(m == method and (arg is None or (p and p[0] == arg)) for m, p in self.node.calls):
                return True
            time.sleep(0.05)
        return False

    def test_sweeps_pay_to_into_the_faucet(self):
        f = self.start(SWEEP_FROM=TADDR, SWEEP_SECONDS=0)
        self.assertTrue(self.wait_for("z_mergetoaddress"), "no sweep")
        (srcs, dest, fee, tlimit, _zlimit, _memo, policy), = [p for m, p in self.node.calls if m == "z_mergetoaddress"][:1]
        self.assertEqual((srcs, dest, fee, tlimit, policy), ([TADDR], SOURCE, None, 1, "AllowRevealedSenders"))
        self.assertIn(("listunspent", [0, 9999999, [TADDR]]), self.node.calls)
        self.assertNotIn("lockunspent", [m for m, _ in self.node.calls])   # nothing to hold back
        for _ in range(50):
            if "faucet_swept_zat_total 5000000000" in f.get("/metrics")[1]:
                break
            time.sleep(0.1)
        self.assertIn("faucet_swept_zat_total 5000000000", f.get("/metrics")[1])

    def test_no_sweep_below_the_minimum_or_off_chain(self):
        self.start(SWEEP_FROM=TADDR, SWEEP_SECONDS=0, SWEEP_MIN_ZAT=10000000000)   # 100 YEC; it holds 50
        self.assertTrue(self.wait_for("listunspent"), "the sweep never looked")
        self.assertNotIn("z_mergetoaddress", [m for m, _ in self.node.calls])
        node2 = Node()
        self.addCleanup(node2.srv.shutdown)
        node2.chain = "main"
        f = Faucet(node2, FAUCET_MODE="testnet", FAUCET_PROFILE="fast", SWEEP_FROM=TADDR, SWEEP_SECONDS=0)
        self.addCleanup(f.stop)
        time.sleep(1)
        self.assertNotIn("z_mergetoaddress", [m for m, _ in node2.calls])
        self.assertNotIn("listunspent", [m for m, _ in node2.calls])

    def test_no_sweep_without_sweep_from(self):
        self.start(SWEEP_SECONDS=0)
        self.assertTrue(self.wait_for("z_getbalance"), "no probe")
        time.sleep(0.3)
        self.assertNotIn("z_mergetoaddress", [m for m, _ in self.node.calls])


CHANGE = "smFaucetChangeAddress000000000000"


def utxo(n, zat, conf=5, address=TADDR, **kw):
    return dict({"txid": f"{n:064x}", "vout": 0, "address": address, "amount": zat / 1e8, "amountZat": zat,
                 "confirmations": conf, "spendable": True}, **kw)


class WithdrawOnly(unittest.TestCase):
    """From the Sapling withdraw-only height (getblockchaininfo.saplingWithdrawOnly.nextblock)."""

    def setUp(self):
        self.node = Node()
        self.node.withdraw_only = {"height": 535072, "nextblock": True}
        self.node.blocks = 535100

    def tearDown(self):
        self.node.srv.shutdown()

    def start(self, **env):
        f = Faucet(self.node, **dict({"FAUCET_MODE": "testnet", "FAUCET_PROFILE": "fast", "AMOUNT_ZAT": 100000000,
                                      "SWEEP_FROM": TADDR, "SWEEP_SECONDS": 0}, **env))
        self.addCleanup(f.stop)
        return f

    def calls(self, method):
        return [p for m, p in self.node.calls if m == method]

    def test_transparent_and_post_quantum_paid_from_transparent_coins_no_sweep(self):
        f = self.start()
        for i, addr in enumerate((PQ_FALCON, TADDR + "x")):
            code, body = f.get(f"/send?addr={addr}", xff=f"203.0.113.{20 + i}")
            self.assertEqual(code, 200, body)
            src, outs, minconf, _fee, policy = self.node.sends()[i]
            self.assertEqual((src, outs, minconf, policy),
                             ("ANY_TADDR", [{"address": addr, "amount": "1.00000000"}], 2, "AllowFullyTransparent"))
        time.sleep(0.5)
        self.assertEqual(self.calls("z_mergetoaddress"), [])
        self.assertEqual(self.calls("z_shieldcoinbase"), [])
        self.assertIn("faucet_sapling_withdraw_only 1", f.get("/metrics")[1])

    def test_change_on_a_fresh_address_is_spent_again_and_others_are_held_back(self):
        # after a first payment the wallet's change sits on a fresh address, not on payTo
        self.node.utxos = [utxo(1, 4900000000, address=CHANGE), utxo(2, 20000000), utxo(3, 30000000, conf=1),
                           utxo(4, 4000), utxo(5, 300000000, generated=True), utxo(6, 50000000, address=PQ_FALCON)]
        f = self.start()
        code, body = f.get(f"/send?addr={PQ_SLH}", xff="203.0.113.60")
        self.assertEqual(code, 200, body)
        self.assertEqual(self.node.sends()[0][0], "ANY_TADDR")
        self.assertIn(("listunspent", [2, 9999999]), self.node.calls)
        (lock, unlock) = self.calls("lockunspent")
        self.assertEqual(lock[0], False)
        # the change coin pays; the 0.2 YEC coin and the dust are held back (the 1-deep coin is not listed
        # at minconf 2 and z_sendmany's minconf skips it; ANY_TADDR never takes coinbase or a PQ coin)
        self.assertEqual(sorted(int(c["txid"], 16) for c in lock[1]), [2, 4])
        self.assertEqual(unlock, [True, lock[1]])
        self.assertEqual(self.node.locked, [])

    def test_many_small_coins_fall_through_to_sapling(self):
        # payTo after a busy day: 1,000 payments of 10,000 zat; 50 of them (the input cap) cover no payment
        self.node.utxos = [utxo(i, 10000) for i in range(1000)]
        f = self.start()
        info = json.loads(f.get("/info")[1])
        self.assertTrue(info["available"])        # by the Sapling address alone
        code, body = f.get(f"/send?addr={PQ_FALCON}", xff="203.0.113.70")
        self.assertEqual(code, 200, body)
        (send,) = self.node.sends()
        self.assertEqual((send[0], send[4]), (SOURCE, "AllowRevealedRecipients"))
        self.assertEqual(self.calls("lockunspent"), [])

    def test_many_small_coins_and_no_sapling_is_not_available(self):
        # /info judges the transparent coins by one payment's rule (the input cap, net of the fee), not the sum
        self.node.utxos = [utxo(i, 10000) for i in range(1000)]     # 0.1 YEC in all
        self.node.balances[SOURCE] = 0.0
        f = self.start(AMOUNT_ZAT=1000000)                          # 0.01 YEC: more than 50 coins net of fees
        self.assertFalse(json.loads(f.get("/info")[1])["available"])
        self.assertEqual(f.get(f"/send?addr={PQ_FALCON}", xff="203.0.113.71")[0], 503)
        self.assertEqual(self.node.sends(), [])

    def test_a_failed_transparent_payment_falls_through_to_sapling(self):
        self.node.fail_any_taddr = True
        f = self.start()
        code, body = f.get(f"/send?addr={PQ_FALCON}", xff="203.0.113.80")
        self.assertEqual(code, 200, body)
        self.assertEqual([s[0] for s in self.node.sends()], ["ANY_TADDR", SOURCE])
        self.assertEqual(self.node.locked, [])

    def test_sapling_paid_from_sapling_while_it_lasts_then_refused_in_plain_words(self):
        f = self.start()
        code, body = f.get(f"/send?addr={ZADDR}", xff="203.0.113.30")
        self.assertEqual(code, 200, body)
        self.assertEqual(self.node.sends()[0][0], SOURCE)
        self.assertEqual(self.node.sends()[0][4], "FullPrivacy")
        self.node.balances[SOURCE] = 1.0005        # below one payment and its fee margin
        code, body = f.get(f"/send?addr={ZADDR}2", xff="203.0.113.31")
        self.assertEqual(code, 409, body)
        for word in ("535072", "tqf", "tqs", "Sapling to Sapling still works", "too low"):
            self.assertIn(word, body)
        self.assertEqual(len(self.node.sends()), 1)
        self.assertIn('faucet_requests_total{kind="refused"} 1', f.get("/metrics")[1])
        # the refused visitor may ask again at once (no window, no rate-limit slot), with a post-quantum address
        code, body = f.get(f"/send?addr={PQ_FALCON}", xff="203.0.113.31")
        self.assertEqual(code, 200, body)
        self.assertEqual(self.node.sends()[1][0], "ANY_TADDR")

    def test_info_reports_withdraw_only(self):
        self.node.balances[SOURCE] = 0.0
        f = self.start()
        info = json.loads(f.get("/info")[1])
        self.assertEqual(info["saplingWithdrawOnly"], {"height": 535072, "active": True})
        self.assertFalse(info["saplingAvailable"])
        self.assertTrue(info["available"])        # payTo's 50 YEC coin still pays transparent and post-quantum

    def test_closes_a_few_blocks_early(self):
        self.node.withdraw_only = {"height": 535072, "nextblock": False}
        self.node.blocks = 535061                 # next block 535,062 = the height less 10
        f = self.start()
        self.assertTrue(json.loads(f.get("/info")[1])["saplingWithdrawOnly"]["active"])
        time.sleep(0.5)
        self.assertEqual(self.calls("z_mergetoaddress"), [])

    def test_height_set_but_not_reached_changes_nothing(self):
        self.node.withdraw_only = {"height": 535072, "nextblock": False}
        self.node.blocks = 535000
        f = self.start()
        for _ in range(100):           # the first sweep, before any payment holds the lock
            if self.calls("z_mergetoaddress"):
                break
            time.sleep(0.05)
        self.assertTrue(self.calls("z_mergetoaddress"))
        code, body = f.get(f"/send?addr={PQ_FALCON}", xff="203.0.113.50")
        self.assertEqual(code, 200, body)
        self.assertEqual(self.node.sends()[0][0], SOURCE)
        self.assertFalse(json.loads(f.get("/info")[1])["saplingWithdrawOnly"]["active"])


class Regtest(unittest.TestCase):
    def test_regtest_mode_unchanged(self):
        node = Node()
        self.addCleanup(node.srv.shutdown)
        f = Faucet(node)
        self.addCleanup(f.stop)
        self.assertTrue(json.loads(f.get("/faucet/info")[1])["regtest"])
        code, body = f.get("/faucet/mine?n=1")
        self.assertEqual(code, 200, body)
        self.assertIn("REGTEST ONLY", f.get("/faucet/")[1])


if __name__ == "__main__":
    unittest.main()
