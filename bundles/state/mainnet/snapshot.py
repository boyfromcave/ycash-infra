#!/usr/bin/env python3
# Copyright (c) 2026 The Ycash developers
# Distributed under the MIT software license, see the accompanying
# file COPYING or https://www.opensource.org/licenses/mit-license.php .
"""Turn a captured mainnet datadir (supervise.py) into a `ycash-state/3` bundle (the tarball stored in
parts; `ycash-state/4` when the datadir holds Yugen proofs, `<network>/yugen/proofs/`), or a stopped kogany state cache into a `kogany-state/2` bundle, archive or pruned
(bundles/state/FORMAT.md).

  snapshot.py statement  --capture S/H --bin BINDIR [--height H]   statement-ycash6.json, treestate.json
  snapshot.py pack       --capture S/H [--part-bytes N]             the tarball's parts, its tree hash
  snapshot.py finalize   --capture S/H [--version V]                manifest.json, SHA256SUMS
  snapshot.py all        --capture S/H --bin BINDIR                 the three, then verify.py
  snapshot.py kogany     --cache DIR --height H --blockhash HASH --out DIR [--ycash-statement FILE]
                         [--storage-mode archive|pruned --lowest-retained-height L]

S/H is a capture directory: `datadir/main/{blocks,chainstate,vaults,...}` (the clone taken at the
stop, never modified), `capture.json`; the bundle is written to `S/H/bundle/`.

The flavour (FORMAT.md) is the capture's: `full-insight` when it holds `blocks/insight-index/` (the
node ran `-experimentalfeatures -insightexplorer -txindex`), `full` otherwise. `--flavour` states it
and is refused when the capture says otherwise: a `full` bundle cut from an insight node would still
carry the `txindex` flag in `blocks/index/`, and a node restored from it without `-txindex` refuses
to start. For `full-insight` the offline node runs with the same three flags and `statement` also
checks the indexes answer at H (a coinbase found through `getrawtransaction`, `getaddressdeltas` and
`getaddressfirstlastheight`), recorded in `meta.json`, not in the statement.

`statement` clones the capture once more (APFS copy-on-write) into a scratch datadir, starts ycashd
on it offline (no peers, no listening, its own RPC port), rolls back any block above H with
`invalidateblock` (the scratch copy is thrown away afterwards; the capture and the live node are
never touched), and writes the statement at H plus the pins it checked. `pack` writes the tarball
from the capture with the fixed headers of the format, and the capture's tree hash (the SHA-256 of
`<sha256>  <path>` lines of every packed file, in tar order) in the same pass; verify.py recomputes
the tree hash from the tarball, which proves the tarball holds exactly the files the statement was
taken from. The gzip stream is cut into parts of `--part-bytes` (default 1 GiB) as it is written
(`<tarball>.000`, `.001`, ...): no whole tarball and no second copy is ever on disk, and the parts
joined in order are byte for byte the tarball a `ycash-state/2` producer writes. Stdlib only
(Python >= 3.9).
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import threading
import time

FORMAT = "ycash-state/3"
# A datadir with a Yugen proof store is packed as v4 (FORMAT.md): a Yugen bundle's proofs are sidecar data
# outside the block files, and a restored node needs them to re-connect (-reindex) and serve its Yugen
# blocks. Only the store's proof files go in; yugen/state.dat (the pool state) is rebuilt by the node.
FORMAT_V4 = "ycash-state/4"
YUGEN_PROOF = re.compile(r"(blk-)?[0-9a-f]{64}\.bin")
PART_BYTES = 1 << 30            # 1 GiB: FORMAT.md v3 "Part size"
KOGANY_FORMAT = "kogany-state/2"
TOP_DIRS = ("blocks", "chainstate", "vaults", "yellowback")
FLAVOURS = ("full", "full-insight")
# the node flags a full-insight producer ran with, and so the offline node and a restored node
# (ycash6 src/init.cpp: -insightexplorer requires -txindex; both are checked against the database)
INSIGHT_CONF = "experimentalfeatures=1\ninsightexplorer=1\ntxindex=1\n"
LEFT_OUT = re.compile(r"(^|/)(LOCK|LOG|LOG\.old.*)$")
HERE = os.path.dirname(os.path.abspath(__file__))
STATE_DIR = os.path.dirname(HERE)

# ycash6's compiled mainnet pins (65cb4ae0f `src/chainparams.cpp`: checkpointData, the Ycash fork
# block UPGRADE_YCASH.hashActivationBlock at 570,000, the chain-supply checkpoint block at 2,800,000).
# The same table is vendored in verify.py and in kogany's qa/kogany_checkpoints.py.
sys.path.insert(0, STATE_DIR)
from verify import KOGANY_NETWORKS, NETWORK_PINS, canonical, check_storage_mode, kogany_tarball_name, tree_line  # noqa: E402

# The networks this tool packs (`--network`, default main): the offline node's network settings and the
# manifest's `profile` (FORMAT.md). The fast testnet's offline node also needs Yugen's verifier settings
# (`--node-arg=-yugenb2verify=... --node-arg=-yugenbplan=...`): ycashd refuses to start without them on a
# network with a Yugen height (ycash6 src/init.cpp, "Review item (5)").
NETWORKS = {
    "main": {"conf": "", "profile": ""},
    "testnet-yb-fast": {"conf": "testnet=1\ntestnetprofile=fast\n", "profile": "fast"},
}


def network_of(a):
    net = getattr(a, "network", None) or "main"
    if net not in NETWORKS:
        die("--network %s: one of %s" % (net, ", ".join(sorted(NETWORKS))))
    return net


def clone_tree(src, dst):
    """Copy a directory tree copy-on-write where the filesystem can (APFS clonefile, Linux reflink)."""
    cmd = ["cp", "-cR"] if sys.platform == "darwin" else ["cp", "-R", "--reflink=auto"]
    subprocess.run(cmd + [src, dst], check=True)


def log(msg):
    print("snapshot: %s" % msg, flush=True)


def die(msg):
    print("snapshot: %s" % msg, file=sys.stderr, flush=True)
    sys.exit(1)


def dump(path, obj):
    with open(path + ".part", "w", encoding="utf-8") as f:
        f.write(canonical(obj))
    os.replace(path + ".part", path)


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(1 << 20)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


class Node:
    """ycashd started offline on a scratch datadir."""

    def __init__(self, bindir, datadir, rpcport, insight=False, network="main", node_args=()):
        self.bindir, self.datadir, self.rpcport = bindir, datadir, rpcport
        self.node_args = list(node_args)
        # No rpcuser/rpcpassword: ycashd writes a .cookie that ycash-cli reads from -datadir.
        with open(os.path.join(datadir, "ycash.conf"), "w") as f:
            f.write("server=1\nrpcbind=127.0.0.1\nrpcallowip=127.0.0.1\nrpcport=%d\n"
                    "listen=0\nconnect=127.0.0.1:9\ndnsseed=0\ndisablewallet=1\nshowmetrics=0\n"
                    % rpcport + NETWORKS[network]["conf"] + (INSIGHT_CONF if insight else ""))
        self.proc = None

    def cli(self, *args, check=True):
        r = subprocess.run([os.path.join(self.bindir, "ycash-cli"), "-datadir=%s" % self.datadir,
                            "-rpcclienttimeout=0"] + [str(a) for a in args], capture_output=True, text=True)
        if check and r.returncode != 0:
            raise RuntimeError("ycash-cli %s: %s" % (args[0], (r.stderr or r.stdout).strip()))
        return r

    def json(self, *args):
        return json.loads(self.cli(*args).stdout)

    def start(self, logpath):
        out = open(logpath, "ab")
        self.proc = subprocess.Popen([os.path.join(self.bindir, "ycashd"), "-datadir=%s" % self.datadir,
                                      "-daemon=0"] + self.node_args, stdin=subprocess.DEVNULL, stdout=out,
                                     stderr=subprocess.STDOUT, start_new_session=True)
        out.close()
        last, same = None, 0
        t0 = time.time()
        while True:
            if self.proc.poll() is not None:
                die("the offline node exited with status %d (see %s)" % (self.proc.returncode, logpath))
            r = self.cli("getblockcount", check=False)
            if r.returncode == 0:
                n = int(r.stdout)
                same = same + 1 if n == last else 0
                last = n
                if same >= 3:
                    return n
            if time.time() - t0 > 7200:
                die("the offline node did not settle in 2 h")
            time.sleep(5)

    def stop(self):
        self.cli("stop", check=False)
        try:
            self.proc.wait(timeout=1800)
        except subprocess.TimeoutExpired:
            self.proc.kill()


def ycashd_version(bindir):
    out = subprocess.run([os.path.join(bindir, "ycashd"), "--version"], capture_output=True, text=True).stdout
    m = re.search(r"version v(\S+)", out)
    if not m:
        die("cannot read ycashd --version")
    full = m.group(1)                          # 6.22.0-rc1-65cb4ae0f
    mm = re.fullmatch(r"(.+)-([0-9a-f]{7,40})", full)
    return (mm.group(1), mm.group(2)) if mm else (full, "")


def capture_flavour(cap, wanted=None, network="main"):
    """The capture's flavour: full-insight when it holds blocks/insight-index/ with a file in it."""
    idx = os.path.join(cap, "datadir", network, "blocks", "insight-index")
    found = "full-insight" if os.path.isdir(idx) and os.listdir(idx) else "full"
    if wanted and wanted != found:
        die("--flavour %s, but the capture is %s (%s): %s" % (
            wanted, found, idx,
            "its blocks/index/ carries the txindex and insightexplorer flags, so a full bundle would not "
            "start without -txindex" if found == "full-insight" else
            "the producer did not run -insightexplorer; there is no insight index to pack"))
    return found


def insight_check(node, h, bh, blk):
    """The address, spent and transaction indexes answer at H: the newest coinbase at or below H that pays
    a transparent address, found through getrawtransaction (txindex), getaddressdeltas over its height
    (address index) and getaddressfirstlastheight. Returns what was checked, for meta.json."""
    feats = node.json("getexperimentalfeatures")
    if "insightexplorer" not in feats:
        die("the offline node runs without insightexplorer: %s" % feats)
    hb, bhb, b = h, bh, blk
    for _ in range(200):
        cb = b["tx"][0]
        tx = node.json("getrawtransaction", cb, 1)
        addrs = [x for o in tx["vout"] for x in o.get("scriptPubKey", {}).get("addresses", [])]
        if addrs:
            addr = addrs[0]
            q = json.dumps({"addresses": [addr], "start": hb, "end": hb})
            deltas = node.json("getaddressdeltas", q)
            if not any(d.get("txid") == cb and d.get("height") == hb for d in deltas):
                die("getaddressdeltas %s at %d does not list coinbase %s" % (addr, hb, cb))
            fl = node.json("getaddressfirstlastheight", addr)
            if not (0 < fl["firstHeight"] <= hb <= fl["lastHeight"] <= h):
                die("getaddressfirstlastheight %s: %s, coinbase at %d, H %d" % (addr, fl, hb, h))
            return {"height": hb, "coinbase": cb, "address": addr, "deltas": len(deltas),
                    "firstHeight": fl["firstHeight"], "lastHeight": fl["lastHeight"]}
        hb -= 1
        bhb = node.cli("getblockhash", hb).stdout.strip()
        b = node.json("getblock", bhb, 1)
    die("no coinbase paying a transparent address in the 200 blocks up to %d" % h)


def statement(a):
    cap = os.path.abspath(a.capture)
    capture = load(os.path.join(cap, "capture.json"))
    h = a.height if a.height is not None else capture["height"]
    net = network_of(a)
    src = os.path.join(cap, "datadir", net)
    if not os.path.isdir(os.path.join(src, "chainstate")):
        die("%s holds no chainstate" % src)
    flavour = capture_flavour(cap, a.flavour, net)
    out = os.path.join(cap, "bundle")
    os.makedirs(out, exist_ok=True)
    scratch = os.path.join(cap, "scratch")
    if os.path.exists(scratch):
        shutil.rmtree(scratch)
    # ycashd keeps mainnet's files at the datadir's root and a testnet's in its own subdirectory
    if net == "main":
        clone_tree(src, scratch)
    else:
        os.makedirs(scratch)
        clone_tree(src, os.path.join(scratch, net))
    node = Node(a.bin, scratch, a.rpcport, insight=flavour == "full-insight", network=net,
                node_args=getattr(a, "node_arg", None) or ())
    insight = None
    t0 = time.time()
    try:
        tip = node.start(os.path.join(cap, "statement-node.log"))
        log("offline node settled at %d (%.0f s)" % (tip, time.time() - t0))
        if tip < h:
            die("the capture's tip %d is below H %d" % (tip, h))
        if tip > h:
            above = node.cli("getblockhash", h + 1).stdout.strip()
            log("tip %d above %d: invalidateblock %s on the scratch copy" % (tip, h, above))
            node.cli("invalidateblock", above)
        bh = node.cli("getblockhash", h).stdout.strip()
        if node.cli("getbestblockhash").stdout.strip() != bh:
            die("the scratch node's tip is not block %d" % h)
        hdr = node.json("getblockheader", bh)
        blk = node.json("getblock", bh, 1)
        log("gettxoutsetinfo at %d" % h)
        utxo = node.json("gettxoutsetinfo")
        if utxo.get("height") not in (None, h) or utxo.get("bestblock") not in (None, bh):
            die("gettxoutsetinfo is not at %d: %s" % (h, utxo))
        vault = None
        r = node.cli("vault_getinfo", check=False)
        if r.returncode == 0:
            v = json.loads(r.stdout)
            dbtip = (v.get("dbtip") or {}).get("hash")
            if dbtip and dbtip != bh:
                die("the vault database is at %s, not %s" % (dbtip, bh))
            vault = v.get("statehash")
        yed = None
        r = node.cli("yed_getstatehash", h, check=False)
        if r.returncode == 0:
            y = json.loads(r.stdout)
            if y.get("blockhash") != bh:
                die("yed_getstatehash is not at %s" % bh)
            yed = y.get("statehash")
        pins = {}
        for ph, phash in sorted(NETWORK_PINS[net].items()):
            if ph > h:
                break
            got = node.cli("getblockhash", ph).stdout.strip()
            if got != phash:
                die("pin %d: the node has %s, ycash6 compiles %s" % (ph, got, phash))
            pins[str(ph)] = got
        tree = node.json("z_gettreestate", str(h))
        info = node.json("getnetworkinfo")
        if flavour == "full-insight":
            insight = insight_check(node, h, bh, blk)
            log("insight indexes answer at %d: %s" % (h, json.dumps(insight, sort_keys=True)))
    finally:
        node.stop()
        shutil.rmtree(scratch, ignore_errors=True)
    supply = (blk.get("chainSupply") or {}).get("chainValueZat")
    st = {"network": net, "height": h, "blockhash": bh, "chainwork": hdr["chainwork"],
          "utxo_hash_serialized": utxo["hash_serialized"], "vault_statehash": vault, "yed_statehash": yed,
          "finalsaplingroot": blk["finalsaplingroot"], "chainsupply_zat": supply}
    dump(os.path.join(out, "statement-ycash6.json"), st)
    dump(os.path.join(out, "treestate.json"), tree)
    version, commit = ycashd_version(a.bin)
    meta = {"time": hdr["time"], "subversion": info["subversion"], "version": version, "commit": commit,
            "pins": pins, "utxo": {k: utxo.get(k) for k in ("transactions", "txouts", "total_amount",
                                                          "disk_size", "bytes_serialized")},
            "statement_seconds": round(time.time() - t0), "flavour": flavour}
    if insight:
        meta["insight_check"] = insight
    dump(os.path.join(cap, "meta.json"), meta)
    log("statement at %d: %s" % (h, json.dumps(st, sort_keys=True)))


def bundle_entries(root, network, flavour="full"):
    """The (path, is_dir) entries under root/network/, filtered and sorted bytewise (FORMAT.md)."""
    found = []
    for top in TOP_DIRS:
        base = os.path.join(root, network, top)
        if not os.path.isdir(base):
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            rel = os.path.relpath(dirpath, root)
            if rel.startswith(os.path.join(network, "blocks", "insight-index")) and flavour != "full-insight":
                dirnames[:] = []
                continue
            found.append((rel, True))
            for fn in filenames:
                p = os.path.join(rel, fn)
                full = os.path.join(root, p)
                if os.path.islink(full) or not os.path.isfile(full):
                    die("%s is neither a regular file nor a directory" % full)
                if LEFT_OUT.search(p) or p == os.path.join(network, "yellowback", "carriers.dat"):
                    continue
                found.append((p, False))
    found += yugen_entries(root, network)
    found.sort(key=lambda e: e[0].encode())
    return found


def yugen_entries(root, network):
    """The Yugen proof store's entries (v4): yugen/ and yugen/proofs/ as directories and the store's proof
    files, or none when it holds no proof file (the bundle is then v3, which has no yugen/). A symlinked
    yugen/ or yugen/proofs/, or a proof name that is not a regular file, is refused, never followed."""
    yugen = os.path.join(root, network, "yugen")
    proofs = os.path.join(yugen, "proofs")
    for d in (yugen, proofs):
        if os.path.islink(d):
            die("%s is a symbolic link: refusing to follow it" % d)
    if not os.path.isdir(proofs):
        return []
    files = []
    for fn in sorted(os.listdir(proofs)):
        if not YUGEN_PROOF.fullmatch(fn):
            continue                                  # not a proof file of the store (none is expected)
        full = os.path.join(proofs, fn)
        if os.path.islink(full) or not os.path.isfile(full):
            die("%s is not a regular file" % full)
        files.append((os.path.join(network, "yugen", "proofs", fn), False))
    if not files:
        return []
    return [(os.path.join(network, "yugen"), True), (os.path.join(network, "yugen", "proofs"), True)] + files


def bundle_format(entries, network):
    """v4 when the entries hold a Yugen proof file, else v3."""
    prefix = os.path.join(network, "yugen", "proofs") + os.sep
    return FORMAT_V4 if any(not d and p.startswith(prefix) for p, d in entries) else FORMAT


class HashingReader:
    def __init__(self, f):
        self.f, self.h = f, hashlib.sha256()

    def read(self, n=-1):
        b = self.f.read(n)
        self.h.update(b)
        return b


class PartWriter:
    """Cuts a stream into `<tarball>.000`, `.001`, ... of exactly `part_bytes` each (the last 1..part_bytes),
    written as `<name>.part` and renamed into place when complete; hashes each part and the whole stream."""

    def __init__(self, tarball, part_bytes):
        if part_bytes < 1:
            raise ValueError("part_bytes must be positive")
        self.tarball, self.part_bytes = tarball, part_bytes
        self.parts, self.whole, self.total = [], hashlib.sha256(), 0
        self.f = self.h = None
        self.n = 0

    def _close_part(self):
        self.f.close()
        name = "%s.%03d" % (os.path.basename(self.tarball), len(self.parts))
        os.replace(self.tarball + ".%03d.part" % len(self.parts), self.tarball + ".%03d" % len(self.parts))
        self.parts.append({"name": name, "bytes": self.n, "sha256": self.h.hexdigest()})
        self.f = self.h = None

    def write(self, b):
        b = memoryview(b)
        while len(b):
            if self.f is None:
                if len(self.parts) >= 1000:
                    raise ValueError("more than 1,000 parts: raise --part-bytes")
                self.f = open(self.tarball + ".%03d.part" % len(self.parts), "wb")
                self.h, self.n = hashlib.sha256(), 0
            take = b[:self.part_bytes - self.n]
            self.f.write(take)
            self.h.update(take)
            self.whole.update(take)
            self.n += len(take)
            self.total += len(take)
            b = b[len(take):]
            if self.n == self.part_bytes:
                self._close_part()

    def close(self):
        """Finish the last part; return the part list."""
        if self.f is not None:
            self._close_part()
        return self.parts


def remove_stale(out, tarball):
    """An earlier pack's tarball or parts (finished or not) in the bundle directory."""
    base = os.path.basename(tarball)
    for n in os.listdir(out):
        if n in (base, base + ".part") or re.fullmatch(re.escape(base) + r"\.\d{3}(\.part)?", n):
            os.remove(os.path.join(out, n))


def pack_tree(root, network, entries, tarball, part_bytes=None):
    """Write the tarball (GNU tar, fixed headers, `gzip -n -6`); return the tree hash. With part_bytes,
    the gzip stream is cut into parts as it is written (PartWriter) and a dict is returned: tree_sha256,
    sha256 and bytes of the whole stream, parts, part_bytes, unpacked_bytes."""
    tree = hashlib.sha256()
    unpacked = 0
    writer, reader, failure = None, None, []
    with open(os.devnull if part_bytes else tarball + ".part", "wb") as out:
        if part_bytes:
            writer = PartWriter(tarball, part_bytes)
            gz = subprocess.Popen(["gzip", "-n", "-6"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

            def drain():
                try:
                    while True:
                        b = gz.stdout.read(1 << 20)
                        if not b:
                            break
                        writer.write(b)
                except Exception as e:          # noqa: BLE001 (reported by the packing thread)
                    failure.append(e)
                    gz.stdout.close()
            reader = threading.Thread(target=drain, daemon=True)
            reader.start()
        else:
            gz = subprocess.Popen(["gzip", "-n", "-6"], stdin=subprocess.PIPE, stdout=out)
        with tarfile.open(fileobj=gz.stdin, mode="w|", format=tarfile.GNU_FORMAT) as t:
            for p, is_dir in entries:
                full = os.path.join(root, p)
                st = os.stat(full)
                ti = tarfile.TarInfo(p + "/" if is_dir else p)
                ti.mtime, ti.uid, ti.gid, ti.uname, ti.gname = 0, 0, 0, "", ""
                # --mode=u=rwX,go=rX
                ti.mode = 0o755 if is_dir or (st.st_mode & 0o111) else 0o644
                if is_dir:
                    ti.type = tarfile.DIRTYPE
                    t.addfile(ti)
                    continue
                ti.size = st.st_size
                unpacked += st.st_size
                with open(full, "rb") as f:
                    r = HashingReader(f)
                    t.addfile(ti, r)
                    if os.fstat(f.fileno()).st_size != st.st_size:
                        die("%s changed while packing" % full)
                tree.update(tree_line(r.h.hexdigest(), p))
        gz.stdin.close()
        if reader is not None:
            reader.join()
            gz.stdout.close()
        if gz.wait() != 0 or failure:
            die("gzip failed" + (": %s" % failure[0] if failure else ""))
    if writer is None:
        os.replace(tarball + ".part", tarball)
        return tree.hexdigest()
    parts = writer.close()
    return {"tree_sha256": tree.hexdigest(), "sha256": writer.whole.hexdigest(), "bytes": writer.total,
            "parts": parts, "part_bytes": part_bytes, "unpacked_bytes": unpacked}


def tarball_name(network, height, flavour="full"):
    return "ycash6-%s-%d-%s.tar.gz" % (network, height, flavour)


def pack(a):
    cap = os.path.abspath(a.capture)
    h = load(os.path.join(cap, "capture.json"))["height"]
    root = os.path.join(cap, "datadir")
    out = os.path.join(cap, "bundle")
    os.makedirs(out, exist_ok=True)
    net = network_of(a)
    flavour = capture_flavour(cap, getattr(a, "flavour", None), net)
    entries = bundle_entries(root, net, flavour)
    if not any(p == net + "/chainstate" for p, _ in entries):
        die("no %s/chainstate in %s" % (net, root))
    t = os.path.join(out, tarball_name(net, h, flavour))
    part_bytes = getattr(a, "part_bytes", None) or PART_BYTES
    if part_bytes < 1:
        die("--part-bytes must be positive")
    remove_stale(out, t)
    t0 = time.time()
    log("packing %d entries (%s) into %s.NNN (parts of %d bytes)" % (len(entries), flavour, t, part_bytes))
    pk = pack_tree(root, net, entries, t, part_bytes=part_bytes)
    pk.update({"entries": len(entries), "flavour": flavour, "format": bundle_format(entries, net),
               "pack_seconds": round(time.time() - t0)})
    dump(os.path.join(cap, "pack.json"), pk)
    log("packed %d bytes in %d part(s) in %.0f s, tree %s" % (pk["bytes"], len(pk["parts"]), time.time() - t0,
                                                            pk["tree_sha256"]))


def write_sums(out):
    names = sorted((n for n in os.listdir(out) if n != "SHA256SUMS" and not n.endswith(".part")), key=str.encode)
    with open(os.path.join(out, "SHA256SUMS.part"), "w") as f:
        for n in names:
            f.write("%s  %s\n" % (sha256_file(os.path.join(out, n)), n))
    os.replace(os.path.join(out, "SHA256SUMS.part"), os.path.join(out, "SHA256SUMS"))


def finalize(a):
    cap = os.path.abspath(a.capture)
    out = os.path.join(cap, "bundle")
    st = load(os.path.join(out, "statement-ycash6.json"))
    meta = load(os.path.join(cap, "meta.json"))
    pk = load(os.path.join(cap, "pack.json"))
    flavour = pk.get("flavour", "full")       # pack.json written before the flavour was recorded: full
    if meta.get("flavour", flavour) != flavour:
        die("the statement was taken as %s, the tarball packed as %s" % (meta["flavour"], flavour))
    if getattr(a, "flavour", None) and a.flavour != flavour:
        die("--flavour %s, but the tarball was packed as %s" % (a.flavour, flavour))
    if st["network"] not in NETWORKS:
        die("the statement's network %r is not one of %s" % (st["network"], ", ".join(sorted(NETWORKS))))
    t = tarball_name(st["network"], st["height"], flavour)
    if "parts" not in pk:
        die("pack.json has no parts (an earlier ycash-state/2 pack): run pack again")
    if [p["name"] for p in pk["parts"]] != ["%s.%03d" % (t, i) for i in range(len(pk["parts"]))]:
        die("pack.json's parts are not %s.000 ..." % t)
    verifiers = sorted(n[len("statement-"):-len(".json")] for n in os.listdir(out)
                       if n.startswith("statement-") and n.endswith(".json"))
    m = dict(st)
    m.update({
        "format": pk.get("format", FORMAT), "line": "ycash6", "profile": NETWORKS[st["network"]]["profile"], "flavour": flavour,
        "version": a.version or meta["version"], "commit": meta["commit"],
        "tarball": t, "sha256": pk["sha256"], "bytes": pk["bytes"], "parts": pk["parts"],
        "part_bytes": pk["part_bytes"], "unpacked_bytes": pk["unpacked_bytes"],
        "tree_sha256": pk["tree_sha256"],
        "created": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(meta["time"])),
        "producer": "ycash-infra/mainnet-snapshot", "verifiers": verifiers, "pins": meta["pins"],
        "treestate": "treestate.json",
    })
    if a.purpose:
        m["purpose"] = a.purpose
    dump(os.path.join(out, "manifest.json"), m)
    write_sums(out)
    log("manifest: %s" % canonical(m).strip())


def run_verify(out, full=True):
    args = [sys.executable, "-I", os.path.join(STATE_DIR, "verify.py")] + (["--tree"] if full else []) + [out]
    return subprocess.run(args).returncode


def kogany(a):
    """A stopped kogany (Zakura) state cache at H as a `kogany-state/2` bundle (FORMAT.md). The storage
    mode and the lowest retained height are the producer's to state (the database holds them in RocksDB,
    which this stdlib tool does not read): `getblockchaininfo.pruned` / `pruneheight` before the stop, or
    the `zakura-prune-state` summary's "new lowest retained height" for a cache pruned offline."""
    mode = getattr(a, "storage_mode", "archive") or "archive"
    low = getattr(a, "lowest_retained_height", None)
    if mode == "pruned" and low is None:
        die("--storage-mode pruned needs --lowest-retained-height (the node's pruneheight)")
    if mode == "archive" and low is not None:
        die("--lowest-retained-height is for --storage-mode pruned")
    net = network_of(a)
    kdir = KOGANY_NETWORKS[net]
    cache = os.path.abspath(a.cache)
    vdir = None
    for major in sorted(os.listdir(os.path.join(cache, "state")), reverse=True):
        cand = os.path.join(cache, "state", major, kdir)
        if re.fullmatch(r"v\d+", major) and os.path.isdir(cand):
            vdir = cand
            break
    if not vdir:
        die("no state/v*/%s under %s" % (kdir, cache))
    with open(os.path.join(vdir, "version")) as f:
        sv = f.read().strip()
    if not re.fullmatch(r"\d+\.\d+\.\d+", sv):
        die("state format version %r" % sv)
    if os.path.exists(os.path.join(vdir, "LOCK")) and a.check_stopped:
        r = subprocess.run(["lsof", "+D", vdir], capture_output=True, text=True)
        if r.stdout.strip():
            die("the kogany state is open by a running process: stop koganyd first")
    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)
    stage = os.path.join(out, ".stage")
    if os.path.exists(stage):
        shutil.rmtree(stage)
    rel = os.path.join("state", os.path.basename(os.path.dirname(vdir)), kdir)
    os.makedirs(os.path.dirname(os.path.join(stage, rel)))
    clone_tree(vdir, os.path.join(stage, rel))
    # the non-finalized state (the blocks above the finalized tip; kogany restores them on
    # reopen): part of the snapshot whenever the cache has any, so the bundle's tip is the node's tip
    nf = os.path.join(cache, "non_finalized_state", kdir)
    nf_files = sorted(os.listdir(nf)) if os.path.isdir(nf) else []
    if nf_files:
        os.makedirs(os.path.join(stage, "non_finalized_state"))
        clone_tree(nf, os.path.join(stage, "non_finalized_state", kdir))
    entries = []
    for dirpath, dirnames, filenames in os.walk(stage):
        if dirpath == stage:
            continue
        r = os.path.relpath(dirpath, stage)
        entries.append((r, True))
        for fn in filenames:
            p = os.path.join(r, fn)
            if not LEFT_OUT.search(p):
                entries.append((p, False))
    entries.sort(key=lambda e: e[0].encode())
    m = {"format": KOGANY_FORMAT, "line": "kogany", "network": net, "height": a.height,
         "blockhash": a.blockhash, "state_format": sv, "producer": "ycash-infra/mainnet-snapshot",
         "version": a.version, "agrees_with": None, "non_finalized_blocks": len(nf_files),
         "storage_mode": mode, "lowest_retained_height": low}
    errors = []
    check_storage_mode(m, errors)
    if errors:
        shutil.rmtree(stage)
        die("; ".join(errors))
    name = kogany_tarball_name(m)
    tree = pack_tree(stage, "state", entries, os.path.join(out, name))
    shutil.rmtree(stage)
    m.update({"tarball": name, "sha256": sha256_file(os.path.join(out, name)),
              "bytes": os.path.getsize(os.path.join(out, name)), "tree_sha256": tree})
    if a.ycash_statement:
        y = load(a.ycash_statement)
        if y["height"] != a.height or y["blockhash"] != a.blockhash or y["network"] != net:  # the tip: compare the same height
            die("the ycash6 statement is at %d %s, not %d %s" % (y["height"], y["blockhash"], a.height, a.blockhash))
        m["agrees_with"] = "ycash6:%s" % sha256_file(a.ycash_statement)
    pins_at = NETWORK_PINS[net].get(a.height)
    if pins_at and pins_at != a.blockhash:
        die("pin %d is %s, not %s" % (a.height, pins_at, a.blockhash))
    dump(os.path.join(out, "manifest.json"), m)
    write_sums(out)
    log("kogany bundle: %s" % canonical(m).strip())


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("statement", "pack", "finalize", "all"):
        sp = sub.add_parser(name)
        sp.add_argument("--capture", required=True)
        sp.add_argument("--bin", required=name in ("statement", "all"))
        sp.add_argument("--height", type=int)
        sp.add_argument("--rpcport", type=int, default=18252)
        sp.add_argument("--version", help="the release name (default: from ycashd --version)")
        sp.add_argument("--purpose", help="why this height (manifest `purpose`)")
        sp.add_argument("--flavour", choices=FLAVOURS,
                        help="full | full-insight (default: the capture's; refused when the capture differs)")
        sp.add_argument("--part-bytes", type=int, default=PART_BYTES,
                        help="the size of every part but the last (default 1 GiB; FORMAT.md v3)")
        sp.add_argument("--network", choices=sorted(NETWORKS), default="main",
                        help="the capture's network: its directory datadir/<network>/ (default main)")
        sp.add_argument("--node-arg", action="append", default=[],
                        help="an extra ycashd argument for the offline node, repeatable (the fast testnet: "
                             "--node-arg=-yugenb2verify=<b2verify> --node-arg=-yugenbplan=<plan dir>)")
    sp = sub.add_parser("kogany")
    sp.add_argument("--cache", required=True, help="kogany's cache dir (holds state/v<major>/mainnet, or testnet)")
    sp.add_argument("--network", choices=sorted(KOGANY_NETWORKS), default="main",
                    help="main, or testnet-yb-fast (kogany's \"Testnet\": state/v<major>/testnet)")
    sp.add_argument("--height", type=int, required=True)
    sp.add_argument("--blockhash", required=True)
    sp.add_argument("--out", required=True)
    sp.add_argument("--version", default="", help="the kogany release or commit that wrote the state")
    sp.add_argument("--ycash-statement", help="statement-ycash6.json at the same height, to agree with")
    sp.add_argument("--no-check-stopped", dest="check_stopped", action="store_false")
    sp.add_argument("--storage-mode", choices=("archive", "pruned"), default="archive",
                    help="the cache's Zakura storage mode (default archive)")
    sp.add_argument("--lowest-retained-height", type=int,
                    help="pruned: the lowest height whose raw transactions the cache keeps (pruneheight)")
    a = ap.parse_args(argv)
    if a.cmd == "statement":
        statement(a)
    elif a.cmd == "pack":
        pack(a)
    elif a.cmd == "finalize":
        finalize(a)
    elif a.cmd == "kogany":
        kogany(a)
        return run_verify(a.out)
    else:
        statement(a)
        pack(a)
        finalize(a)
        return run_verify(os.path.join(os.path.abspath(a.capture), "bundle"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
