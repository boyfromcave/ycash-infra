#!/bin/bash
# shellcheck disable=SC2015  # `a && b || fail`: fail exits, so it is the if-then-else it reads as
# Offline test of files/seedctl: a scratch root (SEEDCTL_ROOT), a fake `docker` on PATH that logs
# what it is asked, and stand-ins for the prefix tools. Checks the per-network lifecycle on one
# host: apply (with the prefix bootstrap and the shared cache), the rendered node arguments and
# ports, prefix-check, status, reset of one network leaving the other alone, sync stopping a
# network no longer configured, boot re-rendering from the applied configs, and the refusals; then a
# pool beside a node (single payout, per miner, paced and with quotes), an explorer (insight, ZMQ, PostgreSQL, Inzyght built on the host, proxy; a
# failed build; install-files refusals), a detached run (and one still holding the lock; status
# before the first applied.json), shared nodes (rpc_serve, node_remote, hosts), and a host without
# the prefix tools.
# Run: infra/testnet-seeds/nodes/tests/seedctl.sh   (make seeds-validate runs it)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
SEEDCTL="$here/../files/seedctl"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export SEEDCTL_ROOT="$T/root" LOG="$T/log" FAKE_HEIGHT=600000 FAKE_IMAGES="$T/images"
O="$SEEDCTL_ROOT/opt/ycash-seed"
D="$SEEDCTL_ROOT/srv/ycash-data"
mkdir -p "$O" "$D" "$T/bin"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; }

printf 'SEED_NAME=seed-0\nVOLUME_ID=vol-0\nEXTERNAL_IP=192.0.2.10\nSWAP_MB=0\n' > "$O/seed.env"
cat > "$O/prefix-restore.sh" <<'EOF'
echo "restore $DATADIR $PREFIX_SUMS_SHA256 $PREFIX_LAST_HEIGHT $PREFIX_NETWORK" >> "$LOG"
mkdir -p "$DATADIR/prefix" && touch "$DATADIR/prefix/VERIFIED"
EOF
cat > "$O/frame.py" <<'EOF'
import os, sys
a = sys.argv[1:]
out = a[a.index("--out") + 1]
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "blk0.dat"), "w").close()
open(os.environ["LOG"], "a").write("frame %s %s %s\n" % (a[a.index("--prefix") + 1], a[a.index("--network") + 1], a[a.index("--magic") + 1]))
EOF
cat > "$T/bin/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> "$LOG"
case "$1" in
  compose) f=$3; shift 3
    case "$1" in
      # FAKE_WARMUP=N: the node a compose up (re)starts answers its next N RPC calls with ycashd's
      # warm-up error, as a real one does while it loads its block index and wallet
      # FAKE_UP_FAIL: compose up fails (a pull or a start that did not succeed)
      up) [ -z "${FAKE_UP_FAIL:-}" ] || exit 1
        echo "up $(sed -n 's/^name: //p' "$f")" >> "$LOG"; [ -z "${FAKE_WARMUP:-}" ] || echo "$FAKE_WARMUP" > "$LOG.warm" ;;
      down) echo "down $(sed -n 's/^name: //p' "$f")" >> "$LOG" ;;
    esac ;;
  image) case "$2" in
      inspect) grep -qxF -- "$3" "$FAKE_IMAGES" 2>/dev/null ;;
      ls) grep -F "${!#}:" "$FAKE_IMAGES" 2>/dev/null || true ;;
      rm) grep -vxF -- "$3" "$FAKE_IMAGES" > "$FAKE_IMAGES.new"; mv "$FAKE_IMAGES.new" "$FAKE_IMAGES" ;;
    esac; exit ;;
  build) [ -z "${FAKE_BUILD_FAIL:-}" ] || { echo "fake build failure"; exit 1; }
    for a in "$@"; do last=$a; done; prev=""; for a in "$@"; do [ "$prev" = -t ] && echo "$a" >> "$FAKE_IMAGES"; prev=$a; done
    [ -s "$last/Dockerfile" ] && [ -x "$last/entrypoint.sh" ] || exit 1 ;;
  buildx) [ -z "${FAKE_NO_BUILDX:-}" ] || [ -e "$FAKE_IMAGES.buildx" ]; exit ;;
  # a private pull (explorer.image_auth): login only into a throwaway DOCKER_CONFIG, the token on stdin
  login) cat > "$LOG.login"; echo "login config=${DOCKER_CONFIG:-default}" >> "$LOG"
    [ -n "${DOCKER_CONFIG:-}" ] && [ -z "${FAKE_LOGIN_FAIL:-}" ] || exit 1
    echo ok > "$DOCKER_CONFIG/config.json"; exit ;;
  logout) echo "logout config=${DOCKER_CONFIG:-default}" >> "$LOG"; rm -f "${DOCKER_CONFIG:-/nonexistent}/config.json"; exit ;;
  pull) [ -s "${DOCKER_CONFIG:-/nonexistent}/config.json" ] || exit 1; echo "${!#}" >> "$FAKE_IMAGES"; exit ;;
  exec)
    case "$2" in postgres-*) echo 510796; exit 0 ;;
      # lightwalletd's lwdinfo: GetLightdInfo and the latest block (FAKE_LWD_HEIGHT), or no answer
      # the x402 host's faucet: its /info (wget inside its container)
      faucet-*) echo '{"mode":"testnet","available":true,"tip":600000,"amountZat":10000000,"powBits":16,"params":false}'; exit 0 ;;
      lightwalletd-*) [ -z "${FAKE_LWD_DOWN:-}" ] || exit 1
        echo "{\"version\":\"v0.4.6\",\"vendor\":\"Ycash\",\"taddrSupport\":true,\"chainName\":\"test\",\"saplingActivationHeight\":280000,\"consensusBranchId\":\"6d5b7a31\",\"blockHeight\":${FAKE_LWD_HEIGHT:-600000},\"latestHeight\":${FAKE_LWD_HEIGHT:-600000}}"; exit 0 ;;
    esac
    case "$2" in ycashd-*)
      w=$(cat "$LOG.warm" 2>/dev/null || echo 0)
      if [ "$w" -gt 0 ]; then echo $((w - 1)) > "$LOG.warm"; echo "error code: -28" >&2; echo "error message: Loading block index..." >&2; exit 1; fi ;;
    esac
    # the x402 host's wallet calls (seedctl-x402): the faucet's addresses, balances and export;
    # FAKE_WALLET_FAIL: the wallet calls fail (a node that cannot answer them yet)
    case " $* " in *" getnewaddress "* | *" z_getnewaddress "* | *" z_listaddresses "* | *" validateaddress "*)
      [ -z "${FAKE_WALLET_FAIL:-}" ] || { echo "error code: -28" >&2; exit 1; } ;;
    esac
    case " $* " in
      *" getnewaddress "*) echo smFakePayToAddress123456789abcdefg; exit 0 ;;
      # FAKE_NOTMINE=t / z: the wallet no longer holds payTo's / the Sapling address's key
      *" validateaddress "*) m=true; [ "${FAKE_NOTMINE:-}" != t ] || m=false
        if [ -n "${FAKE_PQ:-}" ]; then echo '{"isvalid":true,"isscript":false,"pqscheme":"falcon","ismine":true}'
        # an attestor host's seat keys (seedctl-attest): FAKE_PUBKEY is the key every address has
        elif [ -n "${FAKE_PUBKEY:-}" ]; then echo "{\"isvalid\":true,\"isscript\":false,\"ismine\":$m,\"pubkey\":\"$FAKE_PUBKEY\"}"
        else echo "{\"isvalid\":true,\"isscript\":false,\"ismine\":$m}"; fi; exit 0 ;;
      *" z_validateaddress "*) m=true; [ "${FAKE_NOTMINE:-}" != z ] || m=false; echo "{\"isvalid\":true,\"type\":\"sapling\",\"ismine\":$m}"; exit 0 ;;
      *" z_listaddresses "*) echo '[]'; exit 0 ;;
      # the faucet's Sapling address first; once it exists, the private routes' base address
      *" z_getnewaddress sapling "*)
        if [ -s "$SEEDCTL_ROOT/srv/ycash-data/yb-fast/x402/zaddr" ]; then echo ytestsapling1fakeprvaddressqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
        else echo ytestsapling1fakefaucetaddressqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq; fi; exit 0 ;;
      *" z_getbalance ytestsapling1"*) echo 12.5; exit 0 ;;
      *" z_getbalance "*) echo 0.0003; exit 0 ;;
      *" z_exportwallet "*) echo "/var/lib/ycash/export/${!#}"; exit 0 ;;
    esac
    case "${!#}" in
      getblockcount) echo "$FAKE_HEIGHT" ;;
      getblockchaininfo) echo "{\"chain\":\"test\",\"blocks\":$FAKE_HEIGHT,\"headers\":${FAKE_HEADERS:-$FAKE_HEIGHT},\"verificationprogress\":1}" ;;
      getconnectioncount) echo "${FAKE_CONNS:-2}" ;;
      getpeerinfo) echo '[{"inbound":true},{"inbound":false}]' ;;
      # FAKE_YED_INACTIVE: a node where Yellowback is not active (no yed_* calls)
      yed_getinfo) [ -z "${FAKE_YED_INACTIVE:-}" ] || { echo "error code: -32601" >&2; exit 1; }
        echo "{\"height\":$FAKE_HEIGHT,\"attest\":{\"status\":\"ARMED\",\"armed\":true,\"seatedCount\":9},\"params\":{\"attestorSetId\":\"ab\"},\"miner\":{\"quoteKind\":\"quote\",\"quoteAgeSeconds\":42,\"payoutAddress\":\"smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb\"}}" ;;
      # the attestor set's members and this node's pool: seq 3 signed 4 blocks ago, seq 6 30 blocks ago
      yed_listattestors) echo "[{\"seq\":3,\"attestorPubKey\":\"k3\",\"status\":\"ELIGIBLE\",\"seated\":true,\"lastAct\":$((FAKE_HEIGHT - 100)),\"poolFresh\":true},{\"seq\":6,\"attestorPubKey\":\"k6\",\"status\":\"ELIGIBLE\",\"seated\":true,\"lastAct\":$((FAKE_HEIGHT - 100)),\"poolFresh\":false},{\"seq\":9,\"attestorPubKey\":\"k9\",\"status\":\"PENDING\",\"seated\":false,\"lastAct\":0,\"poolFresh\":false}]" ;;
      yed_getattestations) echo "[{\"seq\":3,\"citedHeight\":$((FAKE_HEIGHT - 4)),\"priceMicroUsd\":250000},{\"seq\":6,\"citedHeight\":$((FAKE_HEIGHT - ${FAKE_AGE6:-30})),\"priceMicroUsd\":251000}]" ;;
      getbalance) echo 1.5 ;;
      importprivkey) cat > "$LOG.wif" ;;
    esac ;;
  # a container named in FAKE_ABSENT is missing: an empty line on stdout, then the error (as docker does)
  inspect) case " ${FAKE_ABSENT:-} " in *" $4 "*) echo; echo "Error: No such object: $4" >&2; exit 1 ;; esac
    case "$3" in
      *RestartCount*) case "$4" in ycashd-*) echo "${FAKE_RESTARTS:-0} ${FAKE_OOM:-false}" ;; *) echo "0 false" ;; esac ;;
      *StartedAt*) echo 2026-11-14T10:00:00.123456789Z ;;
      *Health*) echo healthy ;; *Status*) echo running ;; *) echo img ;;
    esac ;;
esac
exit 0
EOF
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$LOG"
case "$*" in
  # a JSON-RPC call to a remote node (seedctl rcli, node_remote): the credential comes on stdin (-K -)
  *'"id":"seedctl"'*)
    cat > "$LOG.curlin"
    case "$*" in
      *'"method":"getblockcount"'*) echo "{\"result\":$FAKE_HEIGHT,\"error\":null}" ;;
      *'"method":"getblockchaininfo"'*) echo "{\"result\":{\"chain\":\"test\",\"blocks\":$FAKE_HEIGHT,\"headers\":$FAKE_HEIGHT,\"verificationprogress\":1},\"error\":null}" ;;
      *'"method":"getpeerinfo"'*) echo '{"result":[{"inbound":true},{"inbound":false},{"inbound":false}],"error":null}' ;;
      *'"method":"getconnectioncount"'*) echo '{"result":3,"error":null}' ;;
      *) echo '{"result":null,"error":{"code":-32601,"message":"Method not found"}}' ;;
    esac; exit 0 ;;
  *api/v1/version*) echo 200; exit 0 ;;
  # a gRPC GetLightdInfo through the lightwallet's proxy (lw_probe): FAKE_LW ok (native: grpc-status
  # in the HTTP/2 trailers, which curl writes with the headers; gRPC-web: in the body's trailer
  # frame), starting (the proxy's 503) or down (no connection)
  *CompactTxStreamer/GetLightdInfo*)
    prev=""; for a in "$@"; do case "$prev" in -o) out=$a ;; -D) hdr=$a ;; esac; prev=$a; done
    cat >/dev/null
    case "${FAKE_LW:-ok}" in
      ok) case "$*" in
          *x-grpc-web*) printf 'HTTP/1.1 200 OK\r\n\r\n' > "$hdr"; printf '\000\000\000\000\002\010\001\200\000\000\000\017grpc-status:0\r\n' > "$out" ;;
          *) printf 'HTTP/2 200\r\ncontent-type: application/grpc\r\n\r\ngrpc-status: 0\r\n' > "$hdr"; : > "$out" ;;
        esac; echo 200 ;;
      starting) printf 'HTTP/2 503\r\n\r\n' > "$hdr"; echo starting > "$out"; echo 503 ;;
      down) echo 000; exit 7 ;;
    esac ;;
  # the x402 host's two routes through its proxy (x4_probe): the free one 200, the paid one 402 with
  # PAYMENT-REQUIRED; FAKE_X4 starting (the proxy's 503) or down (no connection)
  */pricing | */v1/address/*)
    prev=""; for a in "$@"; do case "$prev" in -D) hdr=$a ;; esac; prev=$a; done
    case "${FAKE_X4:-ok}" in
      ok) case "$*" in
          */pricing*) printf 'HTTP/2 200\r\n\r\n' > "$hdr"; echo 200 ;;
          *) printf 'HTTP/2 402\r\npayment-required: eyJ4NDAyVmVyc2lvbiI6Mn0=\r\n\r\n' > "$hdr"; echo 402 ;;
        esac ;;
      starting) printf 'HTTP/2 503\r\n\r\n' > "$hdr"; echo 503 ;;
      down) echo 000; exit 7 ;;
    esac ;;
  # the instance metadata service and SSM GetParameter (seedctl-explorer ssm_secure_parameter)
  *169.254.169.254/latest/api/token*) [ -z "${FAKE_IMDS_DOWN:-}" ] || exit 7; echo imdstoken ;;
  *security-credentials/) echo seed-role ;;
  *security-credentials/seed-role*) echo '{"AccessKeyId":"AKFAKE","SecretAccessKey":"SKFAKE","Token":"STFAKE"}' ;;
  *placement/region*) echo xx-test-1 ;;
  # a mainnet state bundle (seedctl snapshot_restore): the files of FAKE_SNAP_DIR
  *https://snapshots.example.org/*)
    prev=""; out=""; for a in "$@"; do case "$prev" in -o) out=$a ;; esac; prev=$a; url=$a; done
    [ -n "${FAKE_SNAP_DIR:-}" ] && [ -e "$FAKE_SNAP_DIR/${url##*/}" ] && [ -n "$out" ] || exit 22
    cp "$FAKE_SNAP_DIR/${url##*/}" "$out" ;;
  *AmazonSSM.GetParameter*) cat > "$LOG.ssmin"; echo '{"Parameter":{"Name":"/ycash/test/ghcr","Value":"ghp_faketoken"}}' ;;
  *127.0.0.1:3334/status*) echo '{"nodeUp":true,"height":510432,"templateAgeSeconds":0,"miners":2,"connections":2,"accepted":1,"rejected":0,"lastSubmitVerdict":"accepted","payout":"smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb","equihash":"192,7","shares":9,"stale":4,"highHash":3,"shareRatio":32,"uptimeSeconds":60,"minersByKind":{"p2pkh":1,"p2sh":0,"pq":0,"sapling":1,"fixed":0},"minerList":[{"id":0,"kind":"p2pkh","address":"smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb","label":null},{"id":1,"kind":"sapling","address":"ytestsapling1example","label":"rig1"}],"coinbaseCall":true,"pairs":{"addresses":1,"waiting":0,"inFlight":0,"concurrency":2,"requests":3,"failures":0,"lastRoundTripMs":180},"minBlockInterval":60,"nextBlockInSeconds":12,"held":null,"heldStale":0,"paceCandidates":5}' ;;
  *) exit 7 ;;
esac
EOF
cat > "$T/bin/iptables" <<'EOF'
#!/bin/bash
echo "iptables $*" >> "$LOG"
[ "$1" != -C ] || grep -qF -- "iptables -I $2 1 ${*:3}" "$LOG"
EOF
sed 's/iptables/ip6tables/g' "$T/bin/iptables" > "$T/bin/ip6tables"
cat > "$T/bin/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$LOG"
case "$*" in *" install "*docker-buildx*) touch "$FAKE_IMAGES.buildx" ;; esac
EOF
# the kernel log (status counts its OOM kills of ycashd): journalctl prints FAKE_KLOG (short-unix
# times) and, with FAKE_JOURNAL_FAIL, fails after printing it; dmesg prints FAKE_DMESG
cat > "$T/bin/journalctl" <<'EOF'
#!/bin/bash
printf '%s' "${FAKE_KLOG:-}"
[ -z "${FAKE_JOURNAL_FAIL:-}" ] || exit 1
EOF
cat > "$T/bin/dmesg" <<'EOF'
#!/bin/bash
printf '%s' "${FAKE_DMESG:-}"
EOF
# systemd-run: runs the unit's command at once, in the foreground; systemctl: no unit is active
cat > "$T/bin/systemd-run" <<'EOF'
#!/bin/bash
echo "systemd-run $*" >> "$LOG"
while [ "${1#--}" != "$1" ]; do shift; done
"$@" 2>>"$LOG.job" || true
EOF
# systemctl: no unit is active, unless FAKE_ACTIVE names a file that exists (a detached run going)
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
[ -n "${FAKE_ACTIVE:-}" ] && [ -e "$FAKE_ACTIVE" ] && exit 0
exit 3
EOF
chmod +x "$T/bin/journalctl" "$T/bin/dmesg" "$T/bin/docker" "$T/bin/curl" "$T/bin/iptables" "$T/bin/ip6tables" "$T/bin/apt-get" "$T/bin/systemd-run" "$T/bin/systemctl"
export PATH="$T/bin:$PATH"

# A config as the module's network_configs output carries it (locals.tf network_config).
conf() { # name profile p2p rpc magic [image-hex]; slow and legacy restore mainnet-prefix-v1, fast testnet-prefix-v1
  local pn=zcash-testnet ps=c7b55a2a6770df8108d910572cca2dbf643a0418eb0b2d556879928a43cbc403 pl=510247
  case "$2" in slow|legacy) pn=ycash-mainnet ps=456e820511ade7d9ffd8db41b168ee6063050bb05e2af6a651072bbfb74eecd3 pl=3079999 ;; esac
  jq -cn --arg n "$1" --arg p "$2" --argjson p2p "$3" --argjson rpc "$4" --arg m "$5" --arg h "${6:-0000000000000000000000000000000000000000000000000000000000000000}" \
    --arg pn "$pn" --arg ps "$ps" --argjson pl "$pl" '{
    name: $n, profile: $p, network: "testnet", image: ("ghcr.io/example/ycashd@sha256:" + $h),
    p2p_port: $p2p, rpc_port: $rpc, node_args: ("-testnet -testnetprofile=" + $p), dnsseed: false,
    extra_args: "-dbcache=256 -maxconnections=64",
    peers: [("192.0.2.10:" + ($p2p | tostring)), ("192.0.2.11:" + ($p2p | tostring))],
    prefix: {base_url: "https://example.org/prefix", sums_sha256: $ps, last_height: $pl, network: $pn, magic: $m}}'
}
b64() { base64 -w0; }
FAST=$(conf yb-fast fast 18833 18832 f77962d3 | b64)
SLOW=$(conf yb-slow slow 18933 18932 f77962d4 | b64)

# 1. apply fast: the prefix is fetched once into the cache, framed with fast's magic, imported
"$SEEDCTL" apply yb-fast "$FAST" 2>/dev/null
env_fast="$O/net/yb-fast/node.env"
grep -qx 'YCASHD_EXTRA_ARGS=-port=18833 -externalip=192.0.2.10 -testnet -testnetprofile=fast -dnsseed=0 -addnode=192.0.2.11:18833 -dbcache=256 -maxconnections=64 -loadblock=/var/lib/ycash/prefix/load/blk0.dat' "$env_fast" \
  || fail "fast's node arguments: $(grep EXTRA "$env_fast")"
grep -qx 'YCASHD_RPC_PORT=18832' "$env_fast" && grep -qx 'YCASHD_NETWORK=testnet' "$env_fast" && grep -qx 'YCASHD_TESTNET_PROFILE=fast' "$env_fast" && grep -qx 'YCASHD_RPC_BIND=127.0.0.1' "$env_fast" || fail "fast's RPC settings"
grep -q 'container_name: ycashd-yb-fast' "$O/net/yb-fast/compose.yaml" && grep -q 'image: ghcr.io/example/ycashd@sha256:0000' "$O/net/yb-fast/compose.yaml" || fail "fast's compose file"
grep -q "\"$D/yb-fast/node:/var/lib/ycash\"" "$O/net/yb-fast/compose.yaml" || fail "fast's own datadir"
[ "$(grep -c '^restore ' "$LOG")" = 1 ] && grep -q "^restore $D/prefix-cache/zcash-testnet/data c7b55a2a6770df8108d910572cca2dbf643a0418eb0b2d556879928a43cbc403 510247 zcash-testnet$" "$LOG" && grep -q "^frame $D/prefix-cache/zcash-testnet/data/prefix zcash-testnet f77962d3$" "$LOG" || fail "one fetch of testnet-prefix-v1, framed with d3"
[ -s "$D/yb-fast/applied.json" ] && [ "$(stat -c %a "$D/yb-fast/rpc.env")" = 600 ] || fail "applied config and a private rpc.env"
ok "apply fast: prefix fetched and framed, ports, profile, peers without itself"

# 2. apply slow: the cache is reused, framed with slow's magic, its own ports and datadir
"$SEEDCTL" apply yb-slow "$SLOW" 2>/dev/null
grep -q "^restore $D/prefix-cache/ycash-mainnet/data 456e820511ade7d9ffd8db41b168ee6063050bb05e2af6a651072bbfb74eecd3 3079999 ycash-mainnet$" "$LOG" || fail "slow fetched mainnet-prefix-v1 as ycash-mainnet"
grep -q "^frame $D/prefix-cache/ycash-mainnet/data/prefix ycash-mainnet f77962d4$" "$LOG" || fail "slow framed ycash-mainnet with d4"
[ -e "$D/prefix-cache/zcash-testnet/data/prefix/VERIFIED" ] || fail "slow's fetch evicted fast's cache"
grep -q -- '-port=18933 .*-testnetprofile=slow .*-addnode=192.0.2.11:18933' "$O/net/yb-slow/node.env" && grep -qx 'YCASHD_RPC_PORT=18932' "$O/net/yb-slow/node.env" || fail "slow's ports"
ok "apply slow: its own prefix (ycash-mainnet) in its own cache, its own magic and ports"

# 3. prefix-check: at the prefix's last height the -loadblock flags and framed copies go
"$SEEDCTL" prefix-check 2>/dev/null
[ -e "$D/yb-fast/node/prefix/IMPORTED" ] && [ ! -e "$D/yb-fast/node/prefix/load" ] || fail "fast imported"
! grep -q loadblock "$env_fast" || fail "-loadblock retired"
ok "prefix-check retires -loadblock once imported"

# 4. status: one JSON line per network
s=$("$SEEDCTL" status)
[ "$(echo "$s" | jq -r .network | sort | tr '\n' ' ')" = "yb-fast yb-slow " ] && [ "$(echo "$s" | jq -r 'select(.network=="yb-fast") | .inbound')" = 1 ] || fail "status: $s"
ok "status reports each network"

# 5. reset fast: its chain goes, slow is untouched, nothing is downloaded again
touch "$D/yb-fast/node/chainstate-marker" "$D/yb-slow/node/chainstate-marker"
: > "$LOG"
"$SEEDCTL" reset yb-fast "$FAST" 2>/dev/null
[ ! -e "$D/yb-fast/node/chainstate-marker" ] && [ -e "$D/yb-slow/node/chainstate-marker" ] || fail "reset touched the wrong datadir"
! grep -q '^restore ' "$LOG" && grep -q '^frame .* f77962d3$' "$LOG" || fail "reset re-frames from the cache"
! grep -q 'ycash-yb-slow' "$LOG" || fail "reset of fast touched slow's container"
ok "reset fast: its chain only, re-bootstrapped from the cache"

# 6. upgrade fast (a new image): only fast's container is recreated
FAST2=$(conf yb-fast fast 18833 18832 f77962d3 1111111111111111111111111111111111111111111111111111111111111111 | b64)
: > "$LOG"
"$SEEDCTL" apply yb-fast "$FAST2" 2>/dev/null
grep -q 'image: ghcr.io/example/ycashd@sha256:1111' "$O/net/yb-fast/compose.yaml" && grep -q '^up ycash-yb-fast$' "$LOG" && ! grep -q 'ycash-yb-slow' "$LOG" || fail "upgrade of fast"
ok "upgrade fast: new image, slow untouched"

# 7. sync with fast only: slow is stopped, its data kept
ALL=$(jq -cn --argjson f "$(echo "$FAST2" | base64 -d)" '{"yb-fast": $f}' | b64)
: > "$LOG"
"$SEEDCTL" sync "$ALL" 2>"$T/err" || { cat "$T/err"; fail sync; }
grep -q '^down ycash-yb-slow$' "$LOG" && [ -e "$D/yb-slow/node/chainstate-marker" ] || fail "sync stops a removed network and keeps its data"
ok "sync stops a network no longer configured, data kept"

# 8. boot (a new instance on an old volume): re-render from the applied configs
rm -rf "$O/net"
"$SEEDCTL" boot 2>/dev/null
[ -e "$O/net/yb-fast/compose.yaml" ] || fail "boot re-renders"
ok "boot restarts the applied networks"

# 9. refusals: an image by tag, a config for another network, a bad network name
BAD=$(conf yb-fast fast 18833 18832 f77962d3 | jq -c '.image = "ghcr.io/example/ycashd:latest"' | b64)
if "$SEEDCTL" apply yb-fast "$BAD" 2>/dev/null; then fail "accepted an image by tag"; fi
if "$SEEDCTL" apply yb-slow "$FAST" 2>/dev/null; then fail "accepted another network's config"; fi
if "$SEEDCTL" stop '../x' 2>/dev/null; then fail "accepted a bad network name"; fi
INJ=$(conf yb-fast fast 18833 18832 f77962d3 | jq -c '.extra_args = "-x\nYCASHD_RPC_BIND=0.0.0.0"' | b64)
if "$SEEDCTL" apply yb-fast "$INJ" 2>/dev/null; then fail "accepted a newline in extra_args"; fi
ok "refuses a tag, a foreign config, a bad name, an injected line"
# 10. a pool beside fast (the pool host): yolo in the same compose project, the node's credential in
#     a private pool.conf (never on a command line), status with a pool field; removing the pool removes it
POOLED=$(conf yb-fast fast 18833 18832 f77962d3 | jq -c '.pool = {image: "ghcr.io/example/yolo@sha256:2222222222222222222222222222222222222222222222222222222222222222", payout: "smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb", port: 3333, status_port: 3334, text: "testnet pool", share_ratio: 32}' | b64)
: > "$LOG"
"$SEEDCTL" apply yb-fast "$POOLED" 2>"$T/err" || { cat "$T/err"; fail "apply with a pool"; }
c="$O/net/yb-fast/compose.yaml"
grep -q 'container_name: yolo-yb-fast' "$c" && grep -q 'image: ghcr.io/example/yolo@sha256:2222' "$c" && grep -q 'depends_on: \[ycashd\]' "$c" || fail "the yolo service: $(cat "$c")"
grep -qF 'command: ["--conf", "/etc/yolo/pool.conf", "--payout", "smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb", "--bind", "0.0.0.0", "--port", "3333", "--status-port", "3334", "--status-bind", "127.0.0.1", "--max-connections", "64", "--max-per-ip", "4", "--log", "info", "--share-ratio", "32", "--text", "testnet pool"]' "$c" || fail "yolo's command line: $(grep command "$c")"
grep -q 'read_only: true' "$c" && grep -q 'cap_drop: \[ALL\]' "$c" && grep -qF "\"$D/yb-fast/pool.conf:/etc/yolo/pool.conf:ro\"" "$c" || fail "yolo is read-only, no capabilities, the conf mounted read-only"
pw=$(sed -n 's/^YCASHD_RPC_PASSWORD=//p' "$D/yb-fast/rpc.env")
grep -qx "rpcpassword=$pw" "$D/yb-fast/pool.conf" && grep -qx 'rpcport=18832' "$D/yb-fast/pool.conf" && grep -qx 'rpcconnect=127.0.0.1' "$D/yb-fast/pool.conf" && [ "$(stat -c %a "$D/yb-fast/pool.conf")" = 400 ] || fail "pool.conf: the node's credential, its RPC port on loopback, mode 0400"
! grep -q "$pw" "$c" || fail "the RPC password is on yolo's command line"
grep -q '127.0.0.1:3334/status' "$LOG" || fail "apply waits for the pool's status page"
grep -qx 'iptables -I OUTPUT 1 -d 169.254.169.254/32 -m owner --uid-owner 2004 -j REJECT' "$LOG" \
  && grep -qx 'ip6tables -I OUTPUT 1 -d fd00:ec2::254/128 -m owner --uid-owner 2004 -j REJECT' "$LOG" || fail "yolo's uid is refused the metadata service"
"$SEEDCTL" boot 2>/dev/null
[ "$(grep -c '^iptables -I' "$LOG")" = 1 ] || fail "the metadata rule is installed once, not again at boot"
s=$("$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r '.pool.accepted')" = 1 ] && [ "$(echo "$s" | jq -c '[.pool.stale, .pool.highHash, .pool.shares, .pool.shareRatio, (.pool | has("uptimeSeconds"))]')" = '[4,3,9,32,false]' ] && [ "$(echo "$s" | jq -r '.pool.container')" = running ] && [ "$(echo "$s" | jq -r '.pool.payout')" = smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb ] || fail "status with a pool: $s"
ok "a pool beside fast: compose service, private pool.conf, status page waited for and reported"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$FAST2" 2>/dev/null
! grep -q yolo "$O/net/yb-fast/compose.yaml" && grep -q 'docker rm -f yolo-yb-fast' "$LOG" && [ "$("$SEEDCTL" status yb-fast | jq -r 'has("pool")')" = false ] || fail "a pool removed from the config"
ok "a pool removed from the config is removed from the host"
BADPOOL=$(echo "$POOLED" | base64 -d | jq -c '.pool.payout = "x;reboot"' | b64)
if "$SEEDCTL" apply yb-fast "$BADPOOL" 2>/dev/null; then fail "accepted a shell character in the payout"; fi
BADPOOL=$(echo "$POOLED" | base64 -d | jq -c '.pool.image = "ghcr.io/example/yolo:latest"' | b64)
if "$SEEDCTL" apply yb-fast "$BADPOOL" 2>/dev/null; then fail "accepted a pool image by tag"; fi
ok "refuses a pool image by tag and a bad payout"
# 10b. a per-miner pool (yolo pays each miner at its username): no --payout, the paired-jobs options;
#      status passes yolo's per-miner fields through; bad values refused; single mode renders as before
PERMINER=$(echo "$POOLED" | base64 -d | jq -c '.pool += {per_miner: true, coinbase_concurrency: 3, max_paired_per_ip: 6}' | b64)
: > "$LOG"
"$SEEDCTL" apply yb-fast "$PERMINER" 2>"$T/err" || { cat "$T/err"; fail "apply with a per-miner pool"; }
c="$O/net/yb-fast/compose.yaml"
grep -qF 'command: ["--conf", "/etc/yolo/pool.conf", "--coinbase-concurrency", "3", "--max-paired-per-ip", "6", "--bind", "0.0.0.0", "--port", "3333", "--status-port", "3334", "--status-bind", "127.0.0.1", "--max-connections", "64", "--max-per-ip", "4", "--log", "info", "--share-ratio", "32", "--text", "testnet pool"]' "$c" || fail "per-miner yolo's command line: $(grep command "$c")"
! grep -q -- '--payout' "$c" || fail "a per-miner pool passes no --payout"
s=$("$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '[.pool.coinbaseCall, .pool.minersByKind.sapling, .pool.pairs.concurrency, .pool.minerList[1].label]')" = '[true,1,2,"rig1"]' ] || fail "status with a per-miner pool: $s"
for bad in '.pool.per_miner = "yes"' '.pool.coinbase_concurrency = 0' '.pool.coinbase_concurrency = 65' '.pool.coinbase_concurrency = 2.5' \
           '.pool.max_paired_per_ip = 0' '.pool.max_paired_per_ip = 4097' '.pool.coinbase_concurrency = "2\", \"--payout"'; do
  BADPOOL=$(echo "$PERMINER" | base64 -d | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADPOOL" 2>/dev/null; then fail "accepted a per-miner pool with $bad"; fi
done
"$SEEDCTL" apply yb-fast "$POOLED" 2>/dev/null || fail "back to a single-payout pool"
grep -qF '"--payout", "smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb", "--bind"' "$c" && ! grep -q -- '--coinbase-concurrency' "$c" || fail "single mode after per-miner: $(grep command "$c")"
"$SEEDCTL" apply yb-fast "$FAST2" 2>/dev/null || fail "the pool removed again"
ok "a per-miner pool: no --payout, the paired-jobs options, per-miner status fields; bad values refused"
# 10c. block pacing (yolo --min-block-interval): the flag only when above 0, before --share-ratio;
#      status passes the pacing fields through; bad values refused; 0 renders as without it
PACED=$(echo "$POOLED" | base64 -d | jq -c '.pool += {min_block_interval: 60}' | b64)
"$SEEDCTL" apply yb-fast "$PACED" 2>"$T/err" || { cat "$T/err"; fail "apply with a paced pool"; }
c="$O/net/yb-fast/compose.yaml"
grep -qF 'command: ["--conf", "/etc/yolo/pool.conf", "--payout", "smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb", "--bind", "0.0.0.0", "--port", "3333", "--status-port", "3334", "--status-bind", "127.0.0.1", "--max-connections", "64", "--max-per-ip", "4", "--log", "info", "--min-block-interval", "60", "--share-ratio", "32", "--text", "testnet pool"]' "$c" || fail "paced yolo's command line: $(grep command "$c")"
s=$("$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '[.pool.minBlockInterval, .pool.nextBlockInSeconds, .pool.held, .pool.heldStale, (.pool | has("paceCandidates"))]')" = '[60,12,null,0,false]' ] || fail "status with a paced pool: $s"
for bad in '.pool.min_block_interval = -1' '.pool.min_block_interval = 301' '.pool.min_block_interval = 2.5' \
           '.pool.min_block_interval = "60"' '.pool.min_block_interval = "60\", \"--payout"'; do
  BADPOOL=$(echo "$PACED" | base64 -d | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADPOOL" 2>/dev/null; then fail "accepted a paced pool with $bad"; fi
done
"$SEEDCTL" apply yb-fast "$POOLED" 2>/dev/null || fail "back to an unpaced pool"
cp "$c" "$T/unpaced.yaml"
ZEROPACE=$(echo "$POOLED" | base64 -d | jq -c '.pool += {min_block_interval: 0}' | b64)
"$SEEDCTL" apply yb-fast "$ZEROPACE" 2>/dev/null || fail "apply with min_block_interval 0"
cmp -s "$c" "$T/unpaced.yaml" && ! grep -q -- '--min-block-interval' "$c" || fail "min_block_interval 0 changed the compose file: $(diff "$T/unpaced.yaml" "$c")"
"$SEEDCTL" apply yb-fast "$FAST2" 2>/dev/null || fail "the pool removed again"
ok "a paced pool: --min-block-interval only above 0, pacing status fields; bad values refused"
# 10d. pool quotes (README "The pool": "Pool quotes"): the quote agent from seedctl-quote, in the same
#      compose project; the node's credential in a private quote.toml; status with pool.quote; off again
cp "$here/../files/seedctl-quote" "$O/seedctl-quote"
QIMG=ghcr.io/example/ycash-quote@sha256:3333333333333333333333333333333333333333333333333333333333333333
QUOTED=$(echo "$POOLED" | base64 -d | jq -c --arg q "$QIMG" '.pool += {quote: {image: $q, poll_seconds: 75}}' | b64)
: > "$LOG"
"$SEEDCTL" apply yb-fast "$QUOTED" 2>"$T/err" || { cat "$T/err"; fail "apply with pool quotes"; }
c="$O/net/yb-fast/compose.yaml"
grep -q 'container_name: yolo-yb-fast' "$c" && grep -q 'container_name: quote-yb-fast' "$c" && grep -qF "image: $QIMG" "$c" || fail "the quote agent beside yolo: $(cat "$c")"
grep -qF "\"$D/yb-fast/quote.toml:/etc/yellowback-quote/host.toml:ro\"" "$c" && grep -q 'user: "2005:2005"' "$c" && grep -q 'tmpfs: \["/tmp:size=1m,mode=0700,uid=2005,gid=2005"\]' "$c" || fail "the agent: uid 2005, its conf read-only, a private /tmp"
[ "$(grep -c 'read_only: true' "$c")" = 2 ] && [ "$(grep -c 'cap_drop: \[ALL\]' "$c")" = 2 ] || fail "yolo and the agent: read-only, no capabilities"
pw=$(sed -n 's/^YCASHD_RPC_PASSWORD=//p' "$D/yb-fast/rpc.env")
grep -qx "rpc_password = \"$pw\"" "$D/yb-fast/quote.toml" && grep -qx 'rpc_url = "http://127.0.0.1:18832"' "$D/yb-fast/quote.toml" \
  && grep -qx 'poll_seconds = 75' "$D/yb-fast/quote.toml" && ! grep -q 'min_move_bps\|heartbeat' "$D/yb-fast/quote.toml" && [ "$(stat -c %a "$D/yb-fast/quote.toml")" = 400 ] \
  || fail "quote.toml: the node's credential on loopback, the agent's settings, mode 0400"
! grep -q "$pw" "$c" || fail "the node's password is not in the compose file"
grep -qx 'iptables -I OUTPUT 1 -d 169.254.169.254/32 -m owner --uid-owner 2005 -j REJECT' "$LOG" || fail "the agent's uid is refused the metadata service"
s=$("$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '.pool.quote | [.container, .quoteKind, .quoteAgeSeconds]')" = '["running","quote",42]' ] || fail "status with pool quotes: $s"
s=$(FAKE_YED_INACTIVE=1 "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '.pool.quote | [.container, .quoteKind]')" = '["running",null]' ] || fail "status while Yellowback is not active: $s"
for bad in '.pool.quote.poll_seconds = 10' '.pool.quote.poll_seconds = 601' '.pool.quote.poll_seconds = 7.5' \
           '.pool.quote.image = "ghcr.io/example/ycash-quote:latest"' '.pool.payout = "t2UNzUUx8mWBCRYPRezvA363EYXyEpHokyi"'; do
  BADPOOL=$(echo "$QUOTED" | base64 -d | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADPOOL" 2>/dev/null; then fail "accepted pool quotes with $bad"; fi
done
: > "$LOG"
"$SEEDCTL" apply yb-fast "$POOLED" 2>/dev/null || fail "pool quotes off again"
! grep -q quote-yb-fast "$c" && grep -q 'docker rm -f quote-yb-fast' "$LOG" && [ ! -e "$D/yb-fast/quote.toml" ] && [ "$("$SEEDCTL" status yb-fast | jq -r '.pool | has("quote")')" = false ] || fail "pool quotes removed from the config"
"$SEEDCTL" apply yb-fast "$FAST2" 2>/dev/null || fail "the pool removed again"
ok "pool quotes: the agent beside yolo (seedctl-quote), a private quote.toml, status pool.quote; bad values refused; off again"
# 11. an explorer beside fast (the explorer host): the node on the explorer's networks with its
#     indexes, PostgreSQL and the proxy at once, Inzyght (built on the host from the delivered,
#     checked build context) and ZMQ only once the prefix is imported; secrets only in 0400 files
: > "$LOG"; rm -rf "$D/yb-fast" "$O/net/yb-fast"
CTX='{"Dockerfile":"FROM scratch\n","entrypoint.sh":"#!/bin/sh\n"}'
printf '%s' "$CTX" > "$T/ctx.json"
CTXSHA=$(sha256sum < "$T/ctx.json" | cut -d' ' -f1)
HF=$(jq -cn --rawfile x "$T/ctx.json" --rawfile e "$here/../files/seedctl-explorer" '{"inzyght-build.json": {mode: "0644", content: $x}, "seedctl-explorer": {mode: "0644", content: $e}}')
printf '%s' "$HF" > "$T/hf.json"
"$SEEDCTL" install-files "$T/hf.json" 2>/dev/null
cmp -s "$O/inzyght-build.json" "$T/ctx.json" && cmp -s "$O/seedctl-explorer" "$here/../files/seedctl-explorer" || fail "install-files writes the host files byte for byte"
cp "$O/seed.env" "$T/seed.env.before"
for bad in '{"seed.env": {"mode": "0644", "content": "SEED_NAME=evil\n"}}' '{"../x": {"mode": "0644", "content": "x"}}' \
           '{"frame.py": {"mode": "0644", "content": "x"}, "setup.sh": {"mode": "0755", "content": "x"}}' \
           '{"frame.py": {"mode": "0777", "content": "x"}}' '{"frame.py\nseed.env": {"mode": "0644", "content": "x"}}'; do
  printf '%s' "$bad" > "$T/bad.json"
  if "$SEEDCTL" install-files "$T/bad.json" 2>/dev/null; then fail "install-files accepted $bad"; fi
done
cmp -s "$O/seed.env" "$T/seed.env.before" && [ ! -e "$SEEDCTL_ROOT/opt/x" ] && [ ! -e "$O/setup.sh" ] && ! grep -qx x "$O/frame.py" || fail "a refused host file was written"
ok "install-files: the module's names only (the allow-list), modes 0644 or 0755, nothing written on a refusal"
printf 'ycash-local/inzyght:000000000000-000000000000\n' > "$FAKE_IMAGES"   # a stale build
EXPL=$(conf yb-fast fast 18833 18832 f77962d3 | jq -c --arg s "$CTXSHA" '.insight = true | .zmq_port = 28332 | .extra_args += " -disablewallet" | .explorer = {
  hostname: "explorer.example.org", acme_email: "ops@example.org", tls: true, image: null,
  build: {repo: "https://github.com/example/inzyght", commit: "17f505f273c053247b59d20270e4d6a7b74994fb", jobs: 2, context_sha256: $s},
  postgres_image: "docker.io/library/postgres@sha256:3333333333333333333333333333333333333333333333333333333333333333",
  proxy_image: "docker.io/library/caddy@sha256:4444444444444444444444444444444444444444444444444444444444444444",
  threads: 4, mem_limit_mb: 2048, log_level: "INFO", pg_shared_buffers_mb: 256}' | b64)
"$SEEDCTL" apply yb-fast "$EXPL" 2>"$T/err" || { cat "$T/err"; fail "apply with an explorer"; }
c="$O/net/yb-fast/compose.yaml"; e="$O/net/yb-fast/node.env"; IMG=ycash-local/inzyght:17f505f273c0-${CTXSHA:0:12}
grep -qx 'YCASHD_INSIGHT=1' "$e" && grep -qx 'YCASHD_RPC_BIND=0.0.0.0' "$e" && grep -qx 'YCASHD_RPC_ALLOWIP=172.31.250.12' "$e" && ! grep -q zmqpub "$e" && grep -q -- '-loadblock=' "$e" || fail "the node while importing: indexes, RPC for the backend network only, no ZMQ yet: $(cat "$e")"
! grep -q 'network_mode: host' "$c" && grep -q 'ipv4_address: "172.31.250.11"' "$c" && grep -q 'read_only: true' "$c" && grep -q 'container_name: postgres-yb-fast' "$c" && grep -q 'container_name: proxy-yb-fast' "$c" && ! grep -q 'container_name: inzyght-yb-fast' "$c" || fail "while importing: node, PostgreSQL and proxy, no Inzyght: $(cat "$c")"
grep -q 'internal: true' "$c" && grep -qF 'ports: ["80:80", "443:443"]' "$c" && [ "$(grep -c 'ports:' "$c")" = 1 ] || fail "backend internal; the proxy publishes 80 and 443, nothing else publishes"
grep -q "docker build --build-arg INZYGHT_REPO=https://github.com/example/inzyght --build-arg INZYGHT_COMMIT=17f505f273c053247b59d20270e4d6a7b74994fb --build-arg JOBS=2 --label org.ycash.infra.context=$CTXSHA -t $IMG " "$LOG" || fail "Inzyght built from the checked context: $(grep 'docker build' "$LOG")"
grep -q 'docker compose .* pull -q ycashd postgres proxy' "$LOG" || fail "the built image is never pulled"
grep -qx 'docker builder prune -f' "$LOG" && grep -qx 'docker image rm ycash-local/inzyght:000000000000-000000000000' "$LOG" && grep -qxF "$IMG" "$FAKE_IMAGES" || fail "after the build: BuildKit's cache pruned, the stale tag removed, the new one kept"
[ "$(stat -c %a "$O/net/yb-fast/Caddyfile")" = 640 ] && [ "$(stat -c %a "$D/yb-fast/applied.json")" = 600 ] || fail "the Caddyfile (0640) and the config (0600) carry the certificate contact"
cmp -s "$D/yb-fast/explorer/build-context.json" "$T/ctx.json" && cmp -s "$D/seedctl-explorer" "$here/../files/seedctl-explorer" || fail "the build context and seedctl-explorer are kept on the data volume"
[ "$(stat -c %a "$D/yb-fast/explorer/pg.env")" = 400 ] && [ "$(stat -c %a "$D/yb-fast/explorer/inzyght.env")" = 400 ] && [ "$(stat -c %a "$D/yb-fast/explorer")" = 700 ] || fail "the explorer's secrets: 0400 in a 0700 directory"
pgpw=$(sed -n 's/^INZYGHT_DB_PASSWORD=//p' "$D/yb-fast/explorer/pg.env"); pw=$(sed -n 's/^YCASHD_RPC_PASSWORD=//p' "$D/yb-fast/rpc.env")
grep -qx "INZYGHT_PG_PASSWORD=$pgpw" "$D/yb-fast/explorer/inzyght.env" && grep -qx "INZYGHT_RPC_PASSWORD=$pw" "$D/yb-fast/explorer/inzyght.env" && ! grep -rqF -e "$pgpw" -e "$pw" "$O/net/yb-fast" || fail "Inzyght's credentials only in its env file, never in a rendered file"
grep -qx 'explorer.example.org {' "$O/net/yb-fast/Caddyfile" && grep -qx '	email ops@example.org' "$O/net/yb-fast/Caddyfile" && grep -q 'reverse_proxy inzyght:8080' "$O/net/yb-fast/Caddyfile" && grep -q 'user: "2006:2006"' "$c" && [ "$(grep -c 'mem_limit:' "$c")" = 3 ] || fail "the Caddyfile: the name, the contact, Inzyght"
grep -qx 'iptables -I DOCKER-USER 1 -s 172.31.250.0/23 -d 169.254.169.254/32 -j REJECT' "$LOG" || fail "the explorer's networks are refused the metadata service"
grep -qx '    mem_limit: 2304m' "$c" && grep -qx '    memswap_limit: 4352m' "$c" && [ "$(grep -c 'memswap_limit:' "$c")" = 1 ] || fail "the node: 2304 MiB by default (a config without node_mem_limit_mb), 2 GiB of swap beyond it: $(grep mem "$c")"
s=$(FAKE_HEIGHT=255123 FAKE_ABSENT=inzyght-yb-fast "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .explorer.phase)" = "prefix import: 255123 of 510247 (49 %)" ] || fail "status during the import: $s"
[ "$(echo "$s" | jq -c '[.explorer.inzyght, .explorer.image, .explorer.restarts, .explorer.oomKilled, .explorer.nodeStartedAt, .explorer.nodeOomKills, .explorer.nodeOomKillsSinceBoot]')" = '["absent","-",{"ycashd":0,"postgres":0,"inzyght":null,"proxy":0},{"ycashd":false,"postgres":false,"inzyght":null,"proxy":false},"2026-11-14T10:00:00.123456789Z",{"cgroup":0,"host":0},{"cgroup":0,"host":0}]' ] || fail "status: restarts, OOM flags, a missing container without docker's empty line: $s"
s=$(FAKE_HEIGHT=255123 FAKE_ABSENT=inzyght-yb-fast FAKE_RESTARTS=2 "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .explorer.phase)" = "prefix import: 255123 of 510247 (49 %), node restarted 2 times (OOM: no)" ] || fail "a restart during the import: $s"
# the fake node started at 2026-11-14T10:00:00Z = 1794650400; kernel lines as journalctl -o short-unix prints them
cg() { echo "$1.250000 host kernel: Memory cgroup out of memory: Killed process 4242 (ycashd) total-vm:3000000kB, anon-rss:1549184kB"; }
hw() { echo "$1.250000 host kernel: Out of memory: Killed process 4243 (ycashd) total-vm:3000000kB"; }
s=$(FAKE_HEIGHT=255123 FAKE_RESTARTS=1 FAKE_KLOG="$(cg 1794650370)"$'\n' "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .explorer.phase)" = "prefix import: 255123 of 510247 (49 %), node restarted 1 time (OOM: yes)" ] && [ "$(echo "$s" | jq -c '[.explorer.nodeOomKills, .explorer.nodeOomKillsSinceBoot]')" = '[{"cgroup":1,"host":0},{"cgroup":1,"host":0}]' ] || fail "a cgroup OOM kill 30 s before the node's start: $s"
s=$(FAKE_HEIGHT=255123 FAKE_RESTARTS=2 FAKE_KLOG="$(cg 1794646800)"$'\n' "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .explorer.phase)" = "prefix import: 255123 of 510247 (49 %), node restarted 2 times (OOM: no)" ] && [ "$(echo "$s" | jq -c '[.explorer.nodeOomKills, .explorer.nodeOomKillsSinceBoot]')" = '[{"cgroup":0,"host":0},{"cgroup":1,"host":0}]' ] || fail "a kill an hour before the current start is not this restart's: $s"
s=$(FAKE_HEIGHT=255123 FAKE_RESTARTS=1 FAKE_KLOG="$(cg 1794646800)"$'\n'"$(hw 1794650395)"$'\n' "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .explorer.phase)" = "prefix import: 255123 of 510247 (49 %), node restarted 1 time (OOM: yes, the host ran out of memory)" ] && [ "$(echo "$s" | jq -c '[.explorer.nodeOomKills, .explorer.nodeOomKillsSinceBoot]')" = '[{"cgroup":0,"host":1},{"cgroup":1,"host":1}]' ] || fail "a host-wide OOM kill, counted apart from the cgroup ones: $s"
s=$(FAKE_HEIGHT=255123 FAKE_RESTARTS=1 FAKE_JOURNAL_FAIL=1 FAKE_KLOG="$(cg 1794650370)"$'\n' FAKE_DMESG=$'[  812.1] Memory cgroup out of memory: Killed process 4242 (ycashd) total-vm:3000000kB\n' "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c .explorer.nodeOomKillsSinceBoot)" = '{"cgroup":1,"host":0}' ] || fail "a failing journalctl, then dmesg: each kill counted once: $s"
[ "$(FAKE_HEIGHT=255123 FAKE_RESTARTS=1 FAKE_OOM=true "$SEEDCTL" status yb-fast | jq -r .explorer.phase)" = "prefix import: 255123 of 510247 (49 %), node restarted 1 time (OOM: yes)" ] || fail "Docker's OOMKilled flag"
[ "$(FAKE_ABSENT=ycashd-yb-fast "$SEEDCTL" status yb-fast | jq -c '[.container, .image, .explorer.restarts.ycashd, .explorer.nodeStartedAt]')" = '["absent","-",null,null]' ] || fail "status with the node's container missing"
ok "an explorer while the prefix imports: node on its networks, PostgreSQL and proxy, Inzyght built, secrets private; status in percent, restarts and OOM kills"
"$SEEDCTL" prefix-check 2>/dev/null
grep -q -- '-zmqpubhashblock=tcp://172.31.250.11:28332 -zmqpubhashtx=tcp://172.31.250.11:28332' "$e" && ! grep -q loadblock "$e" || fail "ZMQ on the node's backend address after the import: $(grep EXTRA "$e")"
grep -q 'container_name: inzyght-yb-fast' "$c" && grep -q "image: $IMG" "$c" && grep -q 'pull_policy: never' "$c" && grep -q 'INZYGHT_ZMQ_ENDPOINT: "tcp://172.31.250.11:28332"' "$c" && grep -q 'INZYGHT_TRUSTED_PROXIES: "172.31.250.10"' "$c" && grep -q 'user: "2005:2005"' "$c" && grep -q 'ipv4_address: "172.31.250.12"' "$c" || fail "Inzyght after the import: $(cat "$c")"
s=$(FAKE_HEIGHT=510796 "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '[.explorer.indexedHeight, .explorer.httpOnHost, .explorer.httpPublic, .explorer.url, .explorer.inzyght, .explorer.phase]')" = '[510796,"200","200","https://explorer.example.org/","healthy","serving"]' ] && [ "$(echo "$s" | jq 'has("job")')" = false ] || fail "status with an explorer: $s"
[ "$("$SEEDCTL" status yb-fast | jq -r .explorer.phase)" = "indexing: 510796 of 600000" ] || fail "status while Inzyght indexes"
ok "after the import: ZMQ, Inzyght at its fixed address; status reports the phase, the index height and HTTPS"
# a build that fails keeps Inzyght down, never the node: the rest starts, apply fails naming it,
# status says why; the next apply builds and starts it
: > "$FAKE_IMAGES"; : > "$LOG"
if FAKE_BUILD_FAIL=1 FAKE_NO_BUILDX=1 "$SEEDCTL" apply yb-fast "$EXPL" 2>"$T/err"; then fail "apply succeeded without the Inzyght image"; fi
grep -q 'Inzyght is not: docker build failed' "$T/err" && grep -q '^up ycash-yb-fast$' "$LOG" && grep -q 'container_name: ycashd-yb-fast' "$c" && grep -q 'container_name: proxy-yb-fast' "$c" && ! grep -q 'inzyght:' "$c" && ! grep -q 'depends_on: { inzyght' "$c" || fail "a failed build: node, PostgreSQL and proxy up without Inzyght: $(cat "$T/err")"
grep -qx 'apt-get -o DPkg::Lock::Timeout=600 install -y -q --no-install-recommends docker-buildx' "$LOG" || fail "docker-buildx installed with the dpkg lock wait: $(grep apt-get "$LOG")"
s=$("$SEEDCTL" status yb-fast)
echo "$s" | jq -e '(.explorer.phase | startswith("explorer image missing: docker build failed")) and (.explorer.imageMissing | startswith("docker build failed")) and .container == "running"' >/dev/null || fail "status names the missing image: $s"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$EXPL" 2>"$T/err" || { cat "$T/err"; fail "the next apply builds Inzyght"; }
grep -q 'container_name: inzyght-yb-fast' "$c" && [ ! -e "$D/yb-fast/explorer/build-failed" ] && [ "$("$SEEDCTL" status yb-fast | jq '.explorer | has("imageMissing")')" = false ] || fail "the image built on the next apply"
ok "a failed Inzyght build: the node, PostgreSQL and the proxy run, apply and status name it; the next apply recovers"
# a new instance on the old volume: no image, no seedctl-explorer on the root disk; boot rebuilds from the volume's copies
rm -rf "$O/net" "$O/seedctl-explorer" "$O/inzyght-build.json"; : > "$FAKE_IMAGES"; : > "$LOG"
FAKE_ABSENT=proxy-yb-fast "$SEEDCTL" boot 2>/dev/null   # a new instance: no container yet, none recreated
! grep -q -- '--force-recreate' "$LOG" && [ -s "$O/net/yb-fast/restart/proxy.sha256" ] || fail "boot on a new instance: the proxy started with its Caddyfile, recorded, not recreated"
grep -q "docker build .* -t $IMG " "$LOG" && grep -q 'container_name: inzyght-yb-fast' "$c" || fail "boot on a new instance rebuilds Inzyght and renders the explorer"
[ "$(grep -n -m1 '^up ycash-yb-fast$' "$LOG" | cut -d: -f1)" -lt "$(grep -n -m1 '^docker build ' "$LOG" | cut -d: -f1)" ] && [ "$(grep -c '^up ycash-yb-fast$' "$LOG")" = 2 ] || fail "boot starts the node before the build, then Inzyght"
ok "boot on a new instance: the node first, then the image rebuilt from the data volume's copies and Inzyght started"
touch "$D/yb-fast/explorer/pg/PG_VERSION" "$D/yb-fast/explorer/caddy/data/cert"
"$SEEDCTL" reset yb-fast "$EXPL" 2>/dev/null
[ ! -e "$D/yb-fast/explorer/pg/PG_VERSION" ] && [ -e "$D/yb-fast/explorer/caddy/data/cert" ] && grep -qx "INZYGHT_DB_PASSWORD=$pgpw" "$D/yb-fast/explorer/pg.env" || fail "reset: the index goes with the chain; the certificate and the secrets stay"
ok "reset: the index is wiped with the chain, the certificate kept"
# a private image (explorer.image_auth): the host reads the token from SSM itself, logs in to a
# throwaway config for the pull, logs out and deletes it; the token is never in a command line, a
# log or a rendered file; a failed read or login keeps Inzyght out and the rest up
PIMG=ghcr.io/example/inzyght@sha256:5555555555555555555555555555555555555555555555555555555555555555
PRIV=$(echo "$EXPL" | base64 -d | jq -c --arg i "$PIMG" '.explorer.build = null | .explorer.image = $i | .explorer.image_auth = {parameter: "/ycash/test/ghcr", user: "example"}' | b64)
: > "$FAKE_IMAGES"; : > "$LOG"
"$SEEDCTL" apply yb-fast "$PRIV" 2>"$T/err" || { cat "$T/err"; fail "apply with a private image"; }
"$SEEDCTL" prefix-check 2>/dev/null   # the import after the reset done: Inzyght is rendered
grep -qF "$PIMG" "$FAKE_IMAGES" && grep -q 'container_name: inzyght-yb-fast' "$c" && grep -q 'docker compose .* pull -q ycashd postgres proxy' "$LOG" || fail "the private image pulled by seedctl, never by compose"
grep -q '^login config=/' "$LOG" && grep -q '^logout config=/' "$LOG" && ! grep -q 'config=default' "$LOG" && grep -qx ghp_faketoken "$LOG.login" || fail "login and logout in a throwaway DOCKER_CONFIG, the token on stdin"
grep -q '"Name":"/ycash/test/ghcr","WithDecryption":true' "$LOG" && grep -q 'aws:amz:xx-test-1:ssm' "$LOG" && grep -q 'AKFAKE:SKFAKE' "$LOG.ssmin" && ! grep -q -e ghp_faketoken -e SKFAKE "$LOG" && ! grep -rq ghp_faketoken "$O/net/yb-fast" "$D/yb-fast" || fail "the token and the role keys never on a command line, in a log or a file"
[ -z "$(find "${TMPDIR:-/tmp}" -maxdepth 2 -name config.json -path '*/tmp.*' -newer "$T/err" 2>/dev/null)" ] || fail "a docker config left behind"
ok "a private Inzyght image: token from SSM via the instance role, a login for the pull only, logged out and deleted"
: > "$FAKE_IMAGES"; : > "$LOG"
if FAKE_IMDS_DOWN=1 "$SEEDCTL" apply yb-fast "$PRIV" 2>"$T/err"; then fail "apply succeeded without the private image"; fi
FAKE_IMDS_DOWN=1 "$SEEDCTL" prefix-check 2>/dev/null || true
grep -q 'registry token could not be read' "$T/err" && grep -q 'container_name: ycashd-yb-fast' "$c" && grep -q 'container_name: proxy-yb-fast' "$c" && ! grep -q 'container_name: inzyght-yb-fast' "$c" || fail "no token: node, PostgreSQL and proxy up, Inzyght left out: $(cat "$T/err")"
: > "$LOG"
if FAKE_LOGIN_FAIL=1 "$SEEDCTL" apply yb-fast "$PRIV" 2>"$T/err"; then fail "apply succeeded with a refused login"; fi
FAKE_LOGIN_FAIL=1 "$SEEDCTL" prefix-check 2>/dev/null || true
grep -q 'docker login ghcr.io was refused' "$T/err" && grep -q '^logout config=/' "$LOG" && ! grep -q 'container_name: inzyght-yb-fast' "$c" || fail "a refused login: logged out, Inzyght left out"
rm -rf "$O/net"; : > "$FAKE_IMAGES"; : > "$LOG"
FAKE_ABSENT=proxy-yb-fast "$SEEDCTL" boot 2>/dev/null
grep -qF "$PIMG" "$FAKE_IMAGES" && grep -q 'container_name: inzyght-yb-fast' "$c" && [ "$(grep -c '^up ycash-yb-fast$' "$LOG")" = 2 ] || fail "boot on a new instance: the node first, then the private pull and Inzyght"
: > "$FAKE_IMAGES"
"$SEEDCTL" reset yb-fast "$PRIV" 2>/dev/null && "$SEEDCTL" prefix-check 2>/dev/null && grep -qF "$PIMG" "$FAKE_IMAGES" && grep -q 'container_name: inzyght-yb-fast' "$c" || fail "reset with a private image"
BADP=$(echo "$PRIV" | base64 -d | jq -c '.explorer.image_auth.parameter = "no-slash"' | b64)
if "$SEEDCTL" apply yb-fast "$BADP" 2>/dev/null; then fail "accepted a parameter name without a slash"; fi
ok "a private image that cannot be read or logged in for: the rest runs, Inzyght out; boot and reset pull it again"
"$SEEDCTL" apply yb-fast "$EXPL" 2>/dev/null || fail "back to the built image"
BADX=$(echo "$EXPL" | base64 -d | jq -c '.explorer.node_mem_limit_mb = 100' | b64)
if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "accepted a node memory limit of 100 MiB"; fi
MEMX=$(echo "$EXPL" | base64 -d | jq -c '.explorer.node_mem_limit_mb = 3072' | b64)
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null || fail "apply with node_mem_limit_mb"
grep -qx '    mem_limit: 3072m' "$c" && grep -qx '    memswap_limit: 5120m' "$c" || fail "node_mem_limit_mb 3072: $(grep mem "$c")"
BADX=$(echo "$EXPL" | base64 -d | jq -c '.explorer.log_level = "DEBUG"' | b64)
if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "accepted DEBUG (it logs the database password)"; fi
BADX=$(echo "$EXPL" | base64 -d | jq -c '.explorer.hostname = "x\nemail evil"' | b64)
if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "accepted a newline in the host name"; fi
BADX=$(echo "$EXPL" | base64 -d | jq -c '.explorer.build.context_sha256 = "abababababababababababababababababababababababababababababababab"' | b64)
if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "built from a context that does not match its sha256"; fi
ok "node_mem_limit_mb renders the node's limit; refuses a small one, DEBUG, an injected host name, a build context that does not match"
# inbound P2P: the node's P2P port published (IPv4, that port only), the host's address advertised;
# refused with a -listen in the arguments or a non-boolean; without the option, the file as before
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null && cp "$c" "$T/compose.before" || fail "apply without p2p_inbound"
INX=$(echo "$MEMX" | base64 -d | jq -c '.explorer.p2p_inbound = true' | b64)
"$SEEDCTL" apply yb-fast "$INX" 2>/dev/null || fail "apply with p2p_inbound"
grep -qxF '    ports: ["0.0.0.0:18833:18833/tcp"]' "$c" && [ "$(grep -c 'ports:' "$c")" = 2 ] && grep -qF 'ports: ["80:80", "443:443"]' "$c" \
  && [ "$(awk '/^  [a-z]+:$/ { s = $1 } /ports: \["0.0.0.0:18833/ { print s }' "$c")" = "ycashd:" ] || fail "p2p_inbound: the node publishes 18833 on IPv4, the proxy 80 and 443, nothing else: $(grep -n 'ports:' "$c")"
diff <(grep -v '^    ports: \["0.0.0.0:18833:18833/tcp"\]$' "$c") "$T/compose.before" >/dev/null || fail "p2p_inbound changes the published port only"
grep -q -- '-port=18833 -externalip=192.0.2.10 ' "$e" && ! grep -q -- '-listen' "$e" && grep -qx 'YCASHD_LISTEN=1' "$e" || fail "p2p_inbound: the node listens and advertises the host's address: $(cat "$e")"
for bad in '.extra_args += " -listen=0"' '.extra_args += " -nolisten"' '.extra_args += " -listen=false"' '.explorer.p2p_inbound = "yes"'; do
  BADX=$(echo "$INX" | base64 -d | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "p2p_inbound accepted $bad"; fi
done
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null && cmp -s "$c" "$T/compose.before" || fail "p2p_inbound off again: the compose file as before"
ok "p2p_inbound publishes the node's P2P port only, advertises the host's address; refuses a -listen; off renders as before"
# the value-pools page (explorer.pools): our own sidecar at its fixed backend address, the node's
# second RPC client, /pools/ in the Caddyfile; its credential only in a 0400 file; off, everything as before
"$SEEDCTL" prefix-check 2>/dev/null
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null && cp "$c" "$T/compose.nopools" && cp "$O/net/yb-fast/Caddyfile" "$T/Caddyfile.nopools" && cp "$e" "$T/node.env.nopools" || fail "apply before the value-pools page"
grep -q 'container_name: inzyght-yb-fast' "$c" || fail "the prefix is imported before the value-pools checks"
PIMG=ghcr.io/example/ycash-value-pools@sha256:7777777777777777777777777777777777777777777777777777777777777777
POOLX=$(echo "$MEMX" | base64 -d | jq -c --arg i "$PIMG" '.explorer.pools = {image: $i, mem_limit_mb: 128, title: "Ycash fast testnet"}' | b64)
: > "$LOG"
"$SEEDCTL" apply yb-fast "$POOLX" 2>"$T/err" || { cat "$T/err"; fail "apply with the value-pools page"; }
grep -qx 'YCASHD_RPC_ALLOWIP=172.31.250.12 172.31.250.13' "$e" || fail "the node's RPC admits Inzyght and the value-pools service: $(grep ALLOWIP "$e")"
[ "$(awk '/^  [a-z-]+:$/ { s = $1 } /ipv4_address: "172.31.250.13"/ { print s }' "$c")" = "pools:" ] && grep -q "image: $PIMG" "$c" && grep -q 'container_name: pools-yb-fast' "$c" && grep -q 'user: "2007:2007"' "$c" \
  && grep -qx '    mem_limit: 128m' "$c" && grep -q 'RPC_URL: "http://172.31.250.11:18832/"' "$c" && grep -q 'NETWORK_NAME: "Ycash fast testnet"' "$c" && grep -q 'TRUSTED_PROXY: "172.31.250.10"' "$c" \
  && [ "$(grep -c 'ports:' "$c")" = 1 ] && [ "$(grep -c 'read_only: true' "$c")" = 4 ] || fail "the value-pools service: its image, fixed address, user, limit; it publishes nothing: $(cat "$c")"
diff <(grep -v -e '^	# the value-pools page' -e '^	redir /pools /pools/ 308$' -e '^	reverse_proxy /pools/\* pools:8080$' "$O/net/yb-fast/Caddyfile") "$T/Caddyfile.nopools" >/dev/null \
  && [ "$(grep -c -e '^	redir /pools /pools/ 308$' -e '^	reverse_proxy /pools/\* pools:8080$' "$O/net/yb-fast/Caddyfile")" = 2 ] || fail "the Caddyfile gains /pools and nothing else: $(cat "$O/net/yb-fast/Caddyfile")"
[ "$(stat -c %a "$D/yb-fast/explorer/pools.env")" = 400 ] && grep -qx "RPC_PASSWORD=$pw" "$D/yb-fast/explorer/pools.env" && [ -d "$D/yb-fast/explorer/pools" ] && ! grep -rqF -e "$pw" "$O/net/yb-fast" || fail "the value-pools credential only in its 0400 env file"
grep -q 'docker compose .* pull -q ycashd postgres proxy pools' "$LOG" || fail "the value-pools image is pulled (Inzyght's built one is not): $(grep pull "$LOG")"
[ "$("$SEEDCTL" status yb-fast | jq -r '.explorer.pools | type')" = string ] || fail "status names the value-pools container"
for bad in '.explorer.pools.image = "ghcr.io/example/ycash-value-pools:latest"' '.explorer.pools.mem_limit_mb = 10' '.explorer.pools.title = "x\"\n  evil: 1"' '.explorer.pools.title = "x{y}"'; do
  BADX=$(echo "$POOLX" | base64 -d | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "the value-pools page accepted $bad"; fi
done
: > "$LOG"
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null && cmp -s "$c" "$T/compose.nopools" && cmp -s "$O/net/yb-fast/Caddyfile" "$T/Caddyfile.nopools" && cmp -s "$e" "$T/node.env.nopools" \
  && grep -qx 'docker rm -f pools-yb-fast' "$LOG" || fail "the value-pools page off again: every rendered file as before, its container removed"
"$SEEDCTL" apply yb-fast "$POOLX" 2>/dev/null && touch "$D/yb-fast/explorer/pools/samples.jsonl" || fail "apply with the value-pools page again"
"$SEEDCTL" reset yb-fast "$POOLX" 2>/dev/null
[ ! -e "$D/yb-fast/explorer/pools/samples.jsonl" ] && ! grep -q 'container_name: pools-yb-fast' "$c" && ! grep -q '/pools' "$O/net/yb-fast/Caddyfile" && grep -qx 'YCASHD_RPC_ALLOWIP=172.31.250.12 172.31.250.13' "$e" || fail "reset: the samples go with the chain; no value-pools service while the prefix imports"
ok "the value-pools page: a sidecar at its fixed address, /pools in the Caddyfile, its credential private; refuses a tag, a small limit, an injected title; off renders as before; reset wipes its samples"
# Caddy reads its Caddyfile only at its start (admin off) and compose does not recreate a service for a
# bind-mounted file's content: a changed Caddyfile recreates the proxy (that service only, after the
# stack is up), an unchanged one does not
: > "$LOG"
"$SEEDCTL" prefix-check 2>/dev/null   # the import done after the reset: the Caddyfile gains /pools
up=$(grep -n -m1 '^up ycash-yb-fast$' "$LOG" | cut -d: -f1); rc=$(grep -n -- ' up -d --no-deps --force-recreate proxy$' "$LOG" | cut -d: -f1)
grep -q 'reverse_proxy /pools/\* pools:8080' "$O/net/yb-fast/Caddyfile" && [ -n "$rc" ] && [ "$rc" -gt "$up" ] && [ "$(grep -c -- '--force-recreate' "$LOG")" = 1 ] \
  && [ ! -e "$O/net/yb-fast/restart/proxy" ] || fail "prefix-check: a Caddyfile that gained /pools recreates the proxy after the stack is up: $(grep 'docker compose' "$LOG")"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$POOLX" 2>/dev/null || fail "apply with the value-pools page, unchanged"
grep -q '^up ycash-yb-fast$' "$LOG" && ! grep -q -- '--force-recreate' "$LOG" || fail "an unchanged Caddyfile recreated the proxy: $(grep 'docker compose' "$LOG")"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null || fail "apply without the value-pools page"
grep -q -- ' up -d --no-deps --force-recreate proxy$' "$LOG" && [ "$(grep -c -- '--force-recreate' "$LOG")" = 1 ] || fail "a Caddyfile without /pools again recreates the proxy: $(grep 'docker compose' "$LOG")"
# no record of the Caddyfile the running proxy was started with (a host deployed before this code):
# recreated once, recorded, then left alone; a mark for a service not in the stack is only cleared
R2="$O/net/yb-fast/restart"
[ -s "$R2/proxy.sha256" ] && [ "$(cat "$R2/proxy.sha256")" = "$(sha256sum < "$O/net/yb-fast/Caddyfile" | cut -d' ' -f1)" ] || fail "the proxy's record is the Caddyfile's sha256"
rm -f "$R2/proxy.sha256"; echo x > "$R2/pools"; : > "$LOG"
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null || fail "apply with no record"
grep -q -- ' up -d --no-deps --force-recreate proxy$' "$LOG" && [ "$(grep -c -- '--force-recreate' "$LOG")" = 1 ] && [ -s "$R2/proxy.sha256" ] && [ ! -e "$R2/proxy" ] && [ ! -e "$R2/pools" ] \
  || fail "no record: the running proxy recreated once and recorded, the pools mark cleared: $(grep 'docker compose' "$LOG"; ls "$R2")"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null && ! grep -q -- '--force-recreate' "$LOG" || fail "recorded: the next unchanged apply recreated something"
# a stack that is not running yet (no proxy container): the up starts it with the file, no recreate
rm -f "$R2/proxy.sha256"; : > "$LOG"
FAKE_ABSENT=proxy-yb-fast "$SEEDCTL" boot 2>/dev/null
grep -q '^up ycash-yb-fast$' "$LOG" && ! grep -q -- '--force-recreate' "$LOG" && [ -s "$R2/proxy.sha256" ] || fail "a proxy the up creates is not recreated, and is recorded: $(grep 'docker compose' "$LOG")"
# an up that fails records nothing: the mark stays for the next run
rm -f "$R2/proxy.sha256"; : > "$LOG"
FAKE_UP_FAIL=1 "$SEEDCTL" boot 2>/dev/null
[ ! -e "$R2/proxy.sha256" ] && [ -s "$R2/proxy" ] || fail "a failed up wrote the record or dropped the mark: $(ls "$R2")"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$MEMX" 2>/dev/null && grep -q -- ' up -d --no-deps --force-recreate proxy$' "$LOG" && [ -s "$R2/proxy.sha256" ] && [ ! -e "$R2/proxy" ] || fail "the next run after a failed up recreates and records"
ok "a changed or unrecorded Caddyfile recreates a running proxy once the stack is up (apply, prefix-check), recorded only after a successful up; an unchanged one, or a proxy the up creates, is not recreated"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$FAST2" 2>/dev/null
grep -q 'network_mode: host' "$c" && ! grep -q postgres "$c" && grep -q 'docker rm -f postgres-yb-fast inzyght-yb-fast proxy-yb-fast' "$LOG" && grep -qx 'YCASHD_INSIGHT=0' "$e" || fail "an explorer removed from the config"
ok "an explorer removed from the config is removed from the host"
# 12. detach: the command runs as a transient unit (here at once), status reports it
: > "$LOG"
"$SEEDCTL" detach apply yb-fast "$EXPL" 2>/dev/null
grep -q "^systemd-run --unit=ycash-seedctl-job .* $(readlink -f "$SEEDCTL") job$" "$LOG" && [ ! -e "$D/job.args" ] && grep -q 'container_name: postgres-yb-fast' "$c" || fail "detach runs the apply as ycash-seedctl-job"
s=$("$SEEDCTL" status yb-fast)
echo "$s" | jq -e '.job.command == "apply yb-fast" and .job.state == "succeeded" and .job.phase == "done" and (.job.finished | type == "string")' >/dev/null || fail "status reports the detached run: $s"
[ "$(stat -c %a "$D/job.log")" = 600 ] || fail "the job's log is private"
BADJ=$(echo "$EXPL" | base64 -d | jq -c '.explorer.log_level = "DEBUG"' | b64)
"$SEEDCTL" detach apply yb-fast "$BADJ" 2>/dev/null
s=$("$SEEDCTL" status yb-fast)
echo "$s" | jq -e '.job.state == "failed" and (.job.message | test("not valid"))' >/dev/null || fail "a failed detached run: $s"
if "$SEEDCTL" detach stop yb-fast 2>/dev/null; then fail "detach accepted stop"; fi
ok "detach: apply in the background, its result and phase in status"
# 12b. a detached run still going (it holds the host lock): status answers at once with its phase,
#      install-files (a second deploy's first command) refuses at once naming the phase, detach too
mkdir -p "$SEEDCTL_ROOT/run"
jq -cn '{command: "apply yb-fast", state: "running", phase: "building the Inzyght image", phaseSince: "2026-11-14T10:00:00Z", started: "2026-11-14T09:58:00Z"}' > "$D/job.json"
touch "$T/active"; export FAKE_ACTIVE="$T/active"
flock "$SEEDCTL_ROOT/run/ycash-seedctl.lock" sleep 60 & holder=$!
sleep 1
t0=$(date +%s)
s=$(timeout 20 "$SEEDCTL" status yb-fast) || fail "status during a held lock did not answer"
echo "$s" | jq -e '.job.state == "running" and .job.phase == "building the Inzyght image"' >/dev/null || fail "status during a detached run: $s"
if timeout 20 "$SEEDCTL" install-files "$T/hf.json" 2>"$T/err"; then fail "install-files ran during a detached run"; fi
grep -qF 'a detached run is still going: phase building the Inzyght image (seedctl apply yb-fast, since 2026-11-14T10:00:00Z); run status' "$T/err" || fail "install-files during a detached run: $(cat "$T/err")"
if timeout 20 "$SEEDCTL" detach apply yb-fast "$EXPL" 2>"$T/err"; then fail "a second detach started"; fi
grep -qF 'a detached run is still going: phase building the Inzyght image' "$T/err" || fail "detach during a detached run: $(cat "$T/err")"
[ $(($(date +%s) - t0)) -lt 10 ] || fail "status, install-files and detach waited on the lock"
kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
ok "a detached run holding the lock: status answers at once with its phase; install-files and detach refuse at once, naming it"
# 12c. before the first applied.json: status (all) prints the job; after a reboot it is interrupted
mkdir -p "$T/kept"; for f in "$D"/*/applied.json; do mv "$(dirname "$f")" "$T/kept/"; done
s=$("$SEEDCTL" status)
echo "$s" | jq -e '.host == "seed-0" and .job.state == "running" and .job.phase == "building the Inzyght image" and (has("network") | not)' >/dev/null || fail "status all before the first applied.json: $s"
s=$("$SEEDCTL" status yb-fast)
echo "$s" | jq -e '.network == "yb-fast" and .container == "running" and .job.state == "running" and (has("explorer") | not)' >/dev/null || fail "status NET before the first applied.json: $s"
rm -f "$T/active"
s=$("$SEEDCTL" status)
echo "$s" | jq -e '.job.state == "interrupted" and .job.phase == "building the Inzyght image"' >/dev/null || fail "status after a reboot: $s"
"$SEEDCTL" install-files "$T/hf.json" 2>/dev/null || fail "install-files after an interrupted run"
mv "$T/kept"/* "$D/"; rm -f "$D/job.json"; unset FAKE_ACTIVE
[ -z "$(SEEDCTL_ROOT="$T/empty" bash -c 'mkdir -p "$SEEDCTL_ROOT/opt/ycash-seed"; cp "$1" "$SEEDCTL_ROOT/opt/ycash-seed/"; "$2" status' x "$O/seed.env" "$SEEDCTL")" ] || fail "a host with no network and no job prints nothing (as before)"
ok "status before the first applied.json: the job's phase and state, interrupted after a reboot; nothing on a host without a job"
# 14. a lightwallet beside fast (the lightwallet host): the node on the lightwallet's networks with its
#     indexes, the two proxies at once, lightwalletd only once the prefix is imported; the node's
#     credential only in lightwalletd's 0400 conf; status reports GetLightdInfo, the height and the
#     four probes; a reset keeps the certificate; refusals; removed from the config
: > "$LOG"; rm -rf "$D/yb-fast" "$O/net/yb-fast"
jq -cn --rawfile l "$here/../files/seedctl-lightwallet" '{"seedctl-lightwallet": {mode: "0644", content: $l}}' > "$T/hfl.json"
"$SEEDCTL" install-files "$T/hfl.json" 2>/dev/null && cmp -s "$O/seedctl-lightwallet" "$here/../files/seedctl-lightwallet" || fail "install-files: seedctl-lightwallet"
LWC=$(conf yb-fast fast 18833 18832 f77962d3 | jq -c '.insight = true | .extra_args += " -disablewallet" | .lightwallet = {
  hostname: "lightwallet.example.org", acme_email: "ops@example.org", tls: true,
  image: "ghcr.io/example/lightwalletd@sha256:6666666666666666666666666666666666666666666666666666666666666666",
  grpcweb_image: "docker.io/envoyproxy/envoy@sha256:7777777777777777777777777777777777777777777777777777777777777777",
  proxy_image: "docker.io/library/caddy@sha256:4444444444444444444444444444444444444444444444444444444444444444",
  grpcweb_origins: ["https://wallet.example.org"], mem_limit_mb: 768, node_mem_limit_mb: 2304, log_level: 4}')
LW=$(echo "$LWC" | b64)
"$SEEDCTL" apply yb-fast "$LW" 2>"$T/err" || { cat "$T/err"; fail "apply with a lightwallet"; }
c="$O/net/yb-fast/compose.yaml"; e="$O/net/yb-fast/node.env"; L="$D/yb-fast/lightwallet"
grep -qx 'YCASHD_INSIGHT=1' "$e" && grep -qx 'YCASHD_RPC_BIND=172.31.252.11' "$e" && grep -q '^YCASHD_EXTRA_ARGS=.* -rpcbind=127.0.0.1 ' "$e" && [ "$(grep -c -- '-rpcbind=' "$e")" = 1 ] && grep -qx 'YCASHD_RPC_ALLOWIP=172.31.252.12' "$e" && ! grep -q zmqpub "$e" && grep -q -- '-loadblock=' "$e" && grep -q -- '-disablewallet' "$e" || fail "the node while importing: indexes, RPC bound to its backend address and loopback, for lightwalletd's address only, no wallet: $(cat "$e")"
! grep -q 'network_mode: host' "$c" && grep -q 'ipv4_address: "172.31.252.11"' "$c" && grep -q 'container_name: grpcweb-yb-fast' "$c" && grep -q 'container_name: lwproxy-yb-fast' "$c" && ! grep -q 'container_name: lightwalletd-yb-fast' "$c" && grep -q 'mem_limit: 2304m' "$c" && grep -q 'memswap_limit: 4352m' "$c" || fail "while importing: node and the two proxies, no lightwalletd: $(cat "$c")"
grep -qF 'ports: ["80:80", "443:443"]' "$c" && [ "$(grep -c 'ports:' "$c")" = 1 ] && [ "$(awk '/^  [a-z]+:$/ { s = $1 } /ports:/ { print s }' "$c")" = "lwproxy:" ] || fail "only the TLS proxy publishes ports, 80 and 443"
grep -qx 'lightwallet.example.org {' "$O/net/yb-fast/Caddyfile" && grep -qx '	email ops@example.org' "$O/net/yb-fast/Caddyfile" && grep -q 'reverse_proxy h2c://172.31.252.13:8080 {' "$O/net/yb-fast/Caddyfile" && grep -q 'header_up X-Real-IP {remote_host}' "$O/net/yb-fast/Caddyfile" && grep -q 'protocols h1 h2$' "$O/net/yb-fast/Caddyfile" || fail "the Caddyfile: the name, the contact, h2c to the gRPC-web proxy, the client's address"
grep -qF 'allow_origin_string_match: [{"exact":"https://wallet.example.org"}]' "$O/net/yb-fast/envoy.yaml" && grep -qF 'allow_headers: "content-type, x-grpc-web, x-user-agent, grpc-timeout"' "$O/net/yb-fast/envoy.yaml" && ! grep -q 'safe_regex' "$O/net/yb-fast/envoy.yaml" && grep -q 'address: 172.31.252.12, port_value: 9067' "$O/net/yb-fast/envoy.yaml" && grep -q 'prefix: "/cash.z.wallet.sdk.rpc.YellowbackStreamer/"' "$O/net/yb-fast/envoy.yaml" && grep -q 'direct_response: { status: 404 }' "$O/net/yb-fast/envoy.yaml" && ! grep -q 'admin' "$O/net/yb-fast/envoy.yaml" || fail "envoy.yaml: the listed origin and the gRPC-web request headers only, lightwalletd's two services only, no admin"
pw=$(sed -n 's/^YCASHD_RPC_PASSWORD=//p' "$D/yb-fast/rpc.env")
[ "$(stat -c %a "$L/lightwalletd.conf")" = 400 ] && grep -qx "rpcpassword=$pw" "$L/lightwalletd.conf" && grep -qx 'rpcbind=172.31.252.11' "$L/lightwalletd.conf" && grep -qx 'rpcport=18832' "$L/lightwalletd.conf" && ! grep -rqF -e "$pw" "$O/net/yb-fast" && [ "$(stat -c %a "$D/yb-fast/applied.json")" = 600 ] || fail "the node's credential only in lightwalletd's 0400 conf; the config (with the contact) root only"
grep -qx 'iptables -I DOCKER-USER 1 -s 172.31.252.0/23 -d 169.254.169.254/32 -j REJECT' "$LOG" || fail "the lightwallet's networks are refused the metadata service"
s=$(FAKE_HEIGHT=255123 "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .lightwallet.phase)" = "prefix import: 255123 of 510247 (49 %)" ] && [ "$(echo "$s" | jq -c '[.lightwallet.restarts, .lightwallet.nodeOomKills]')" = '[{"ycashd":0,"lightwalletd":0,"grpcweb":0,"lwproxy":0},{"cgroup":0,"host":0}]' ] || fail "status during the import: $s"
ok "a lightwallet while the prefix imports: node on its networks, the two proxies, credential private; status in percent"
"$SEEDCTL" prefix-check 2>/dev/null
grep -q 'container_name: lightwalletd-yb-fast' "$c" && grep -q 'LWD_TRUSTED_PROXY_CIDRS: "172.31.252.13/32"' "$c" && grep -q 'LWD_YELLOWBACK: "1"' "$c" && grep -q 'LWD_INSECURE: "1"' "$c" && grep -q 'user: "2002:2002"' "$c" && grep -q 'ipv4_address: "172.31.252.12"' "$c" && grep -qF "$L/lightwalletd.conf:/etc/lightwalletd/ycash.conf:ro" "$c" && grep -q 'mem_limit: 768m' "$c" && grep -q 'depends_on: { lightwalletd: { condition: service_started } }' "$c" && ! grep -q loadblock "$e" || fail "lightwalletd after the import: $(cat "$c")"
s=$(FAKE_HEIGHT=600000 "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '[.lightwallet.phase, .lightwallet.height, .lightwallet.getLightdInfo.chainName, .lightwallet.getLightdInfo.consensusBranchId, .lightwallet.grpcOnHost, .lightwallet.grpcWebOnHost, .lightwallet.grpcPublic, .lightwallet.grpcWebPublic, .lightwallet.url, .lightwallet.grpc, .lightwallet.lightwalletd, .lightwallet.node]')" = '["serving",600000,"test","6d5b7a31","0","0","0","0","https://lightwallet.example.org","lightwallet.example.org:443","healthy",{"blocks":600000,"headers":600000,"connections":2}]' ] || fail "status serving: $s"
grep -q -- "--resolve lightwallet.example.org:443:127.0.0.1 .*--http2 .*https://lightwallet.example.org/cash.z.wallet.sdk.rpc.CompactTxStreamer/GetLightdInfo" "$LOG" && grep -q -- "--http1.1 -H content-type: application/grpc-web+proto" "$LOG" || fail "the probes: native gRPC over HTTP/2 and gRPC-web, on this host for the name"
[ "$(FAKE_LWD_HEIGHT=599000 "$SEEDCTL" status yb-fast | jq -r .lightwallet.phase)" = "lightwalletd is catching up: 599000 of 600000" ] || fail "status while lightwalletd catches up"
[ "$(FAKE_HEADERS=600500 "$SEEDCTL" status yb-fast | jq -c '[.lightwallet.phase, .lightwallet.node.headers]')" = '["the node is catching up: 600000 of 600500 headers",600500]' ] || fail "status while the node is behind its peers' headers"
[ "$(FAKE_HEADERS=600001 "$SEEDCTL" status yb-fast | jq -r .lightwallet.phase)" = serving ] || fail "status: one header ahead (a block in flight) is still serving"
[ "$(FAKE_CONNS=0 "$SEEDCTL" status yb-fast | jq -c '[.lightwallet.phase, .lightwallet.node.connections]')" = '["the node has no peers (height 600000): it cannot know the network'"'"'s tip",0]' ] || fail "status with a node without peers"
[ "$(FAKE_LWD_DOWN=1 "$SEEDCTL" status yb-fast | jq -c '[.lightwallet.phase, .lightwallet.getLightdInfo, .lightwallet.height]')" = '["lightwalletd is starting (no GetLightdInfo yet)",null,null]' ] || fail "status before lightwalletd answers"
[ "$(FAKE_LW=starting "$SEEDCTL" status yb-fast | jq -c '[.lightwallet.phase, .lightwallet.grpcOnHost, .lightwallet.grpcWebPublic]')" = '["starting (the TLS proxy answers gRPC http 503, gRPC-web http 503 on this host)","http 503","http 503"]' ] || fail "status with the proxy not through"
[ "$(FAKE_LW=down "$SEEDCTL" status yb-fast | jq -r .lightwallet.grpcPublic)" = none ] || fail "status without a connection"
ok "after the import: lightwalletd at its fixed address, trusting the gRPC-web proxy only; status reports GetLightdInfo, the height, the node's headers and peers, and the four probes"
mkdir -p "$L/cache/db" && touch "$L/cache/db/blocks" "$L/caddy/data/cert"
"$SEEDCTL" reset yb-fast "$LW" 2>/dev/null
[ ! -e "$L/cache/db/blocks" ] && [ -e "$L/caddy/data/cert" ] && [ -e "$L/lightwalletd.conf" ] && grep -q 'docker rm -f .* lightwalletd-yb-fast grpcweb-yb-fast lwproxy-yb-fast' "$LOG" || fail "reset: the block cache goes with the chain; the certificate stays"
ok "reset: lightwalletd's cache goes with the chain, the certificate stays"
PLAIN=$(echo "$LWC" | jq -c '.lightwallet.tls = false | .lightwallet.grpcweb_origins = ["https://wallet.example.org", "http://localhost:5173"]' | b64)
"$SEEDCTL" apply yb-fast "$PLAIN" 2>/dev/null || fail "apply plain HTTP"
grep -qx ':80 {' "$O/net/yb-fast/Caddyfile" && grep -q 'protocols h1 h2c$' "$O/net/yb-fast/Caddyfile" && grep -qF 'ports: ["80:80"]' "$c" && grep -qF 'allow_origin_string_match: [{"exact":"https://wallet.example.org"},{"exact":"http://localhost:5173"}]' "$O/net/yb-fast/envoy.yaml" || fail "plain HTTP: port 80 with h2c; the origins exactly"
: > "$LOG"; "$SEEDCTL" status yb-fast >/dev/null
grep -q -- "--http2-prior-knowledge .*http://127.0.0.1/cash.z" "$LOG" || fail "plain HTTP: the native probe is h2c on this host"
ok "plain HTTP (no name): port 80, h2c for native gRPC; CORS for the listed origins only"
for bad in '.lightwallet.grpcweb_origins = ["https://x.example.org/path"]' '.lightwallet.grpcweb_origins = []' '.lightwallet.grpcweb_origins = ["*"]' 'del(.lightwallet.grpcweb_origins)' '.lightwallet.image = "ghcr.io/example/lightwalletd:latest"' \
           '.lightwallet.hostname = "x\nemail evil"' '.lightwallet.log_level = 7' '.insight = false' '.lightwallet.mem_limit_mb = 100' \
           '.explorer = {"hostname": "explorer.example.org"}' '.network = "mainnet"'; do
  BADL=$(echo "$LWC" | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADL" 2>/dev/null; then fail "a lightwallet accepted $bad"; fi
done
ok "refuses a lightwallet with a bad origin, a tag, a bad name or level, no indexes, a small limit, an explorer beside it, on mainnet"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$FAST" 2>/dev/null
grep -q 'network_mode: host' "$c" && ! grep -q lwproxy "$c" && grep -q 'docker rm -f lightwalletd-yb-fast grpcweb-yb-fast lwproxy-yb-fast' "$LOG" && [ "$("$SEEDCTL" status yb-fast | jq 'has("lightwallet")')" = false ] || fail "a lightwallet removed from the config"
ok "a lightwallet removed from the config is removed from the host"
# 15. an x402 host beside fast: the node on the x402 networks with its wallet and indexes, RPC for
#     the three services only; the TLS proxy alone during the import, on 443 only; the facilitator,
#     the API and the faucet after it, once the faucet's addresses exist; the secrets private;
#     status; a reset keeps the wallet; the backup; refusals; removed from the config
: > "$LOG"; rm -rf "$D/yb-fast" "$O/net/yb-fast"
jq -cn --rawfile l "$here/../files/seedctl-x402" '{"seedctl-x402": {mode: "0644", content: $l}}' > "$T/hfx.json"
"$SEEDCTL" install-files "$T/hfx.json" 2>/dev/null && cmp -s "$O/seedctl-x402" "$here/../files/seedctl-x402" || fail "install-files: seedctl-x402"
X4C=$(conf yb-fast fast 18833 18832 f77962d3 | jq -c '.insight = true | .extra_args += " -listen=0 -exportdir=/var/lib/ycash/export -rpcthreads=8 -rpcworkqueue=64" | .x402 = {
  hostname: "x402.example.org", acme_email: "ops@example.org", tls: true, explorer_url: "https://explorer.example.org", lightwalletd: "lightwallet.example.org:443",
  api_image: "ghcr.io/example/x402-ycash-chain-api@sha256:8888888888888888888888888888888888888888888888888888888888888888",
  facilitator_image: "ghcr.io/example/x402-ycash-facilitator@sha256:9999999999999999999999999999999999999999999999999999999999999999",
  faucet_image: "ghcr.io/example/faucet@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  proxy_image: "docker.io/library/caddy@sha256:4444444444444444444444444444444444444444444444444444444444444444",
  price_exact_zat: 10000, price_broadcast_zat: 10000, zero_conf_cap_zat: 100000,
  paid_per_minute: 120, unpaid_per_minute: 30, free_per_minute: 120, conn_rate_limit: 60,
  faucet: {amount_zat: 10000000, daily_cap_zat: 1000000000, per_ip: 1, per_address: 1, window_seconds: 86400, pow_bits: 16, sweep_min_zat: 1000000},
  node_mem_limit_mb: 1536, api_mem_limit_mb: 256, facilitator_mem_limit_mb: 192, faucet_mem_limit_mb: 96}')
X4=$(echo "$X4C" | b64)
"$SEEDCTL" apply yb-fast "$X4" 2>"$T/err" || { cat "$T/err"; fail "apply with an x402"; }
c="$O/net/yb-fast/compose.yaml"; e="$O/net/yb-fast/node.env"; X="$D/yb-fast/x402"; cf="$O/net/yb-fast/Caddyfile"
grep -qx 'YCASHD_INSIGHT=1' "$e" && grep -qx 'YCASHD_RPC_BIND=172.31.254.11' "$e" && grep -q '^YCASHD_EXTRA_ARGS=.* -rpcbind=127.0.0.1 ' "$e" && grep -qx 'YCASHD_RPC_ALLOWIP=172.31.254.12 172.31.254.13 172.31.254.14' "$e" && ! grep -q -- '-disablewallet' "$e" && grep -q -- '-exportdir=/var/lib/ycash/export -rpcthreads=8' "$e" && grep -q -- '-loadblock=' "$e" || fail "the x402 node while importing: indexes, its wallet, RPC on its backend address for the three services only: $(cat "$e")"
grep -q 'ipv4_address: "172.31.254.11"' "$c" && grep -q 'container_name: x402proxy-yb-fast' "$c" && ! grep -q -e 'container_name: facilitator-' -e 'container_name: x402api-' -e 'container_name: faucet-' "$c" && grep -q 'mem_limit: 1536m' "$c" && grep -q 'memswap_limit: 3584m' "$c" && ! grep -q YCASHD_MNEMONIC_FILE "$c" || fail "while importing: the node and the TLS proxy only: $(cat "$c")"
grep -qF 'ports: ["443:443"]' "$c" && [ "$(grep -c 'ports:' "$c")" = 1 ] && [ "$(awk '/^  [a-z0-9]+:$/ { s = $1 } /ports:/ { print s }' "$c")" = "x402proxy:" ] && grep -q 'edge: { ipv4_address: "172.31.255.10" }' "$c" || fail "only the TLS proxy publishes a port, 443 alone, at its fixed edge address"
grep -qx 'x402.example.org {' "$cf" && grep -q 'disable_http_challenge' "$cf" && grep -qx '		email ops@example.org' "$cf" && grep -q 'auto_https disable_redirects' "$cf" && grep -q 'max_header_size 64KB' "$cf" && grep -q 'reverse_proxy 172.31.254.14:8080 {' "$cf" && grep -q 'reverse_proxy 172.31.254.12:4021 {' "$cf" && grep -q '@faucet path /faucet /faucet/ /faucet/index.html /faucet/testnet.js /faucet/info /faucet/challenge /faucet/send$' "$cf" && ! grep -q metrics "$cf" && grep -q 'header_up X-Forwarded-For {remote_host}' "$cf" || fail "the Caddyfile: TLS-ALPN only, the contact, the faucet's own paths (never /metrics), the API for the rest, the client's address"
pw=$(sed -n 's/^YCASHD_RPC_PASSWORD=//p' "$D/yb-fast/rpc.env")
[ "$(stat -c %a "$X/facilitator.json")" = 400 ] && [ "$(jq -r .rpc.password "$X/facilitator.json")" = "$pw" ] && [ "$(jq -c '[.rpc.url, .testnetProfile, .confirmations, .network]' "$X/facilitator.json")" = '["http://172.31.254.11:18832/","fast",{"minimum":-1,"maximum":1},"ycash:testnet"]' ] && [ "$(jq -r .apiKey "$X/facilitator.json")" = "$(cat "$X/secrets/api-key")" ] && ! grep -rqF -e "$pw" "$O/net/yb-fast" && [ "$(stat -c %a "$X/secrets")" = 700 ] && [ "$(stat -c %a "$X/secrets/api-key")" = 600 ] && [[ "$(cat "$X/secrets/api-key")" =~ ^[0-9a-f]{64}$ ]] && [ "$(stat -c %a "$D/yb-fast/applied.json")" = 600 ] || fail "the facilitator's 0400 config holds the credential and the API key; the generated secrets private; nothing in the rendered files"
grep -qx 'iptables -I DOCKER-USER 1 -s 172.31.254.0/23 -d 169.254.169.254/32 -j REJECT' "$LOG" && grep -qx 'iptables -I DOCKER-USER 1 -p tcp -d 172.31.255.10/32 --dport 443 -m conntrack --ctstate NEW -m hashlimit --hashlimit-above 60/minute --hashlimit-burst 120 --hashlimit-mode srcip --hashlimit-name x402-yb-fast -j DROP' "$LOG" || fail "the metadata rule and the per-address connection limit: $(grep iptables "$LOG")"
s=$(FAKE_HEIGHT=255123 "$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .x402.phase)" = "prefix import: 255123 of 510247 (49 %)" ] && [ "$(echo "$s" | jq -c '[.x402.payTo, .x402.restarts]')" = '[null,{"ycashd":0,"facilitator":0,"api":0,"faucet":0,"proxy":0}]' ] || fail "status during the import: $s"
ok "an x402 host while the prefix imports: the node with its wallet on its networks, the TLS proxy on 443 alone, secrets private, the connection limit"
# the import's check cannot make the faucet's addresses (the wallet does not answer): the prefix
# is retired all the same, and the next check retries the x402 services (the host otherwise stays at
# "api absent, faucet absent" for good)
FAKE_WALLET_FAIL=1 "$SEEDCTL" prefix-check 2>"$T/err" || { cat "$T/err"; fail "prefix-check on the x402 host"; }
[ -e "$D/yb-fast/node/prefix/IMPORTED" ] && [ ! -e "$X/payto" ] && ! grep -q 'container_name: x402api-' "$c" && grep -q 'container_name: facilitator-yb-fast' "$c" && grep -q 'the next check retries' "$T/err" || fail "a failed first x402_up after the import: $(cat "$T/err")"
"$SEEDCTL" prefix-check 2>"$T/err" || { cat "$T/err"; fail "the next prefix-check on the x402 host"; }
[ "$(cat "$X/payto" 2>/dev/null)" = smFakePayToAddress123456789abcdefg ] && [[ "$(cat "$X/zaddr")" == ytestsapling1fake* ]] || fail "the faucet's addresses after the import: $(cat "$T/err")"
grep -q 'container_name: facilitator-yb-fast' "$c" && grep -q 'container_name: x402api-yb-fast' "$c" && grep -q 'container_name: faucet-yb-fast' "$c" && grep -q 'X402_FACILITATOR_CONFIG: /etc/x402/facilitator.json' "$c" && grep -q 'user: "2008:2008"' "$c" && grep -q 'user: "2009:2009"' "$c" && grep -q 'user: "2010:2010"' "$c" && [ "$(grep -c 'read_only: true' "$c")" = 5 ] && [ "$(grep -c 'cap_drop: \[ALL\]' "$c")" = 5 ] && [ "$(grep -c 'healthcheck:' "$c")" = 3 ] && ! grep -q loadblock "$e" || fail "after the import: the three services, each its own uid, read-only, no capabilities, a healthcheck: $(cat "$c")"
awk '/^  (api|facilitator|faucet):$/ { s = 1 } /^  x402proxy:$/ { s = 0 } s && /edge/ { bad = 1 } END { exit bad }' "$c" || fail "the three services are on the internal network only"
[ "$(stat -c %a "$X/api.env")" = 400 ] && grep -qx 'API_PAY_TO=smFakePayToAddress123456789abcdefg' "$X/api.env" && grep -qx 'API_PRICE_ZAT=10000' "$X/api.env" && grep -qx 'API_PRICE_BROADCAST_ZAT=10000' "$X/api.env" && grep -qx 'API_ZERO_CONF_CAP_ZAT=100000' "$X/api.env" && grep -qx 'API_PAID_PER_MINUTE=120' "$X/api.env" && grep -qx 'API_UNPAID_PER_MINUTE=30' "$X/api.env" && grep -qx 'X402_NETWORK=ycash:testnet' "$X/api.env" && grep -qx "API_RPC_PASSWORD=$pw" "$X/api.env" && grep -qx 'API_RPC_URL=http://172.31.254.11:18832/' "$X/api.env" && grep -qx "FACILITATOR_API_KEY=$(cat "$X/secrets/api-key")" "$X/api.env" && grep -qx 'FACILITATOR_URL=http://172.31.254.13:4022' "$X/api.env" && grep -qx 'API_TRUST_PROXY=1' "$X/api.env" && grep -qx 'API_LINK_FAUCET=https://x402.example.org/faucet/' "$X/api.env" && grep -qx 'API_LINK_EXPLORER=https://explorer.example.org' "$X/api.env" && grep -qx 'API_LINK_LIGHTWALLETD=lightwallet.example.org:443' "$X/api.env" && ! grep -q MERCHANT_ "$X/api.env" || fail "the API's environment: $(sed 's/=.*//' "$X/api.env" | tr '\n' ' ')"
[ "$(stat -c %a "$X/faucet.env")" = 400 ] && grep -qx 'FAUCET_MODE=testnet' "$X/faucet.env" && grep -qx 'FAUCET_PROFILE=fast' "$X/faucet.env" && grep -qx "FAUCET_FROM=$(cat "$X/zaddr")" "$X/faucet.env" && grep -qx 'SWEEP_FROM=smFakePayToAddress123456789abcdefg' "$X/faucet.env" && grep -qx 'AMOUNT_ZAT=10000000' "$X/faucet.env" && grep -qx 'DAILY_CAP_ZAT=1000000000' "$X/faucet.env" && grep -qx 'POW_BITS=16' "$X/faucet.env" && grep -qx 'TRUSTED_PROXY_HOPS=1' "$X/faucet.env" && grep -qx 'PARAMS_ENABLED=0' "$X/faucet.env" && grep -qx 'SWEEP_MIN_CONF=2' "$X/faucet.env" || fail "the faucet's environment"
s=$("$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '[.x402.phase, .x402.payTo, .x402.faucetBalance, .x402.payToBalance, .x402.faucetInfo.available, .x402.freeOnHost, .x402.paidOnHost, .x402.freePublic, .x402.paidPublic, .x402.url, .x402.api, .x402.node]')" = '["serving","smFakePayToAddress123456789abcdefg","12.5","0.0003",true,"200","402 payment-required","200","402 payment-required","https://x402.example.org","healthy",{"blocks":600000,"headers":600000,"connections":2}]' ] || fail "status serving: $s"
grep -q -- "--resolve x402.example.org:443:127.0.0.1 https://x402.example.org/v1/address/smFakePayToAddress123456789abcdefg" "$LOG" || fail "the paid probe on this host, for the name, at payTo"
[ "$(FAKE_X4=starting "$SEEDCTL" status yb-fast | jq -r .x402.phase)" = "starting (the TLS proxy answers 503 on the free route, 503 on the paid route, on this host)" ] || fail "status with the proxy not through"
[ "$(FAKE_CONNS=0 "$SEEDCTL" status yb-fast | jq -r .x402.phase)" = "the node has no peers (height 600000): it cannot know the network's tip" ] || fail "status with a node without peers"
ok "after the import: the faucet's addresses, the facilitator, the API and the faucet on the internal network, their environments; status serving with balances and both routes"
mkdir -p "$D/yb-fast/node/testnet-yb-fast" && echo keys > "$D/yb-fast/node/testnet-yb-fast/wallet.dat" && touch "$X/caddy/data/cert"
"$SEEDCTL" reset yb-fast "$X4" 2>"$T/err" || { cat "$T/err"; fail "reset on the x402 host"; }
[ "$(cat "$D/yb-fast/node/testnet-yb-fast/wallet.dat")" = keys ] && [ -e "$D/yb-fast/node/prefix/FRAMED" ] && [ -e "$X/caddy/data/cert" ] && [ -s "$X/payto" ] && [ ! -e "$X/keep" ] && grep -q 'docker rm -f .* facilitator-yb-fast x402api-yb-fast faucet-yb-fast x402proxy-yb-fast' "$LOG" || fail "reset: the chain goes, the faucet's wallet, the addresses and the certificate stay (and the prefix still frames)"
ok "reset: the chain goes; the faucet's wallet comes back after the bootstrap; the certificate and the addresses stay"
# a reset whose datadir already holds a wallet when the kept one returns (and a keep left by an
# interrupted reset): neither wallet is deleted, the kept one is set aside with a timestamp, and said so
mkdir -p "$X/keep/testnet-yb-fast" && echo stale > "$X/keep/testnet-yb-fast/wallet.dat"
echo keys2 > "$D/yb-fast/node/testnet-yb-fast/wallet.dat"
"$SEEDCTL" reset yb-fast "$X4" 2>"$T/err" || { cat "$T/err"; fail "reset with a keep left behind"; }
grep -q 'an earlier reset left a wallet aside that never returned: the wallet in .*/x402/keep is kept at .*/x402/keep\.[0-9]\{14\}' "$T/err" && [ "$(cat "$X"/keep.*/testnet-yb-fast/wallet.dat)" = stale ] && [ "$(cat "$D/yb-fast/node/testnet-yb-fast/wallet.dat")" = keys2 ] && [ ! -e "$X/keep" ] || fail "an old keep is set aside, never overwritten: $(cat "$T/err"; ls "$X")"
rm -rf "$X"/keep.*
"$SEEDCTL" reset yb-fast "$X4" 2>/dev/null; mkdir -p "$X/keep/testnet-yb-fast" && echo kept > "$X/keep/testnet-yb-fast/wallet.dat"   # a reset interrupted after the move
echo other > "$D/yb-fast/node/testnet-yb-fast/wallet.dat"
"$SEEDCTL" apply yb-fast "$X4" 2>"$T/err" || { cat "$T/err"; fail "apply over a datadir that holds a wallet"; }
grep -q 'the datadir already holds a wallet, so the kept one did not replace it: the wallet in .*/x402/keep is kept at .*/x402/keep\.[0-9]\{14\} (nothing was deleted' "$T/err" && [ "$(cat "$X"/keep.*/testnet-yb-fast/wallet.dat)" = kept ] && [ "$(cat "$D/yb-fast/node/testnet-yb-fast/wallet.dat")" = other ] && [ ! -e "$X/keep" ] || fail "a kept wallet that cannot return is set aside, never deleted: $(cat "$T/err")"
rm -rf "$X"/keep.*
ok "a kept wallet that cannot return, or a keep an interrupted reset left, moves to keep.<time>, with a message; nothing is deleted"
# the import's check restarts the node (the -loadblock flags go): its RPC is warming up when the
# check reaches the wallet, which it waits for rather than failing
FAKE_WARMUP=2 "$SEEDCTL" prefix-check 2>"$T/err"; rm -f "$LOG.warm"
[ -e "$D/yb-fast/node/prefix/IMPORTED" ] && grep -q 'container_name: x402api-yb-fast' "$c" && [ "$(cat "$X/owned" 2>/dev/null)" = "$(cat "$X/payto") $(cat "$X/zaddr")" ] || fail "prefix-check after the reset, the node's RPC warming up after its restart: $(cat "$T/err")"
"$SEEDCTL" x402-backup yb-fast 2>/dev/null | grep -q "^the faucet wallet's export: $D/yb-fast/node/export/faucet[0-9]\{14\} " || fail "x402-backup prints the export's path"
echo "a phrase" > "$X/mnemonic"; "$SEEDCTL" apply yb-fast "$X4" 2>/dev/null
grep -q 'environment: { YCASHD_MNEMONIC_FILE: /run/ycash/mnemonic }' "$c" && grep -qF "$X/mnemonic:/run/ycash/mnemonic:ro" "$c" || fail "an operator's recovery phrase is mounted read-only for the wallet's creation"
rm -f "$X/mnemonic"
ok "x402-backup names the export; a placed recovery phrase reaches the node read-only"
# the cached addresses are re-checked against the wallet on every x402_up: one it cannot spend stops
# the API and the faucet with what to do, and they are not rendered again until the wallet holds both
for which in t z; do
  : > "$LOG"
  if FAKE_NOTMINE=$which "$SEEDCTL" apply yb-fast "$X4" 2>"$T/err"; then fail "the API kept a payTo the wallet cannot spend ($which)"; fi
  grep -q 'does not hold the spending key of .*so the API and the faucet are stopped' "$T/err" && grep -q 'docker rm -f x402api-yb-fast faucet-yb-fast' "$LOG" && ! grep -q -e 'container_name: x402api-' -e 'container_name: faucet-' "$c" && grep -q 'container_name: facilitator-yb-fast' "$c" && [ ! -e "$X/owned" ] || fail "a cached address not the wallet's ($which): $(cat "$T/err")"
  if [ "$which" = t ]; then grep -q "the API's payTo smFakePayToAddress123456789abcdefg (NET/x402/payto)" "$T/err" || fail "names payTo"; else grep -q "the faucet's Sapling address ytestsapling1fake.* (NET/x402/zaddr)" "$T/err" || fail "names the Sapling address"; fi
done
"$SEEDCTL" boot 2>/dev/null || true; ! grep -q 'container_name: x402api-' "$c" || fail "boot re-rendered the API before the wallet was checked again"
"$SEEDCTL" apply yb-fast "$X4" 2>"$T/err" || { cat "$T/err"; fail "apply once the wallet holds both again"; }
grep -q 'container_name: x402api-yb-fast' "$c" && [ "$(cat "$X/owned")" = "$(cat "$X/payto") $(cat "$X/zaddr")" ] || fail "the API returns once the wallet holds both addresses"
ok "a cached payTo or Sapling address the wallet cannot spend stops the API and the faucet, with what to do; they return once it can"
PLAINX=$(echo "$X4C" | jq -c '.x402.tls = false | .x402.conn_rate_limit = 30' | b64)
: > "$LOG"; "$SEEDCTL" apply yb-fast "$PLAINX" 2>/dev/null || fail "apply plain HTTP"
grep -qx ':80 {' "$cf" && grep -q 'auto_https off' "$cf" && grep -qF 'ports: ["80:80"]' "$c" && grep -q -- '--dport 80 .*--hashlimit-above 30/minute' "$LOG" && grep -q -- '^iptables -D DOCKER-USER\|^iptables -I DOCKER-USER 1 -p tcp' "$LOG" || fail "plain HTTP: port 80, the limit replaced"
ok "plain HTTP (no name): port 80 alone; a changed connection limit replaces the rule"
for bad in '.x402.api_image = "ghcr.io/example/a:latest"' '.x402.hostname = "x\nemail evil"' '.insight = false' '.x402.faucet.daily_cap_zat = 1' \
           '.x402.faucet.pow_bits = 40' '.x402.price_exact_zat = 0' '.x402.explorer_url = "javascript:alert(1)"' '.x402.paid_per_minute = 0' \
           '.lightwallet = {"hostname": "lw.example.org"}' '.network = "mainnet"' '.x402.node_mem_limit_mb = 100'; do
  BADX=$(echo "$X4C" | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "an x402 accepted $bad"; fi
done
ok "refuses an x402 with an image by tag, a bad name, no indexes, a cap below a payment, bad limits, prices or link, a lightwallet beside it, on mainnet"
rm -f "$X/payto"
if FAKE_PQ=1 "$SEEDCTL" apply yb-fast "$X4" 2>"$T/err"; then fail "a post-quantum payTo accepted"; fi
grep -q 'is not a plain transparent address' "$T/err" || fail "a post-quantum payTo: $(cat "$T/err")"
ok "refuses a payTo the wallet made post-quantum"
# 15b. the private routes (x402.shielded): a base Sapling address of their own, a receipt key made
#      on the host and kept, the registry directory shared by the API and the facilitator alone
#      (their common group), both configured; refusals; turned off again
SHC=$(echo "$X4C" | jq -c '.x402.shielded = {price_zat: 20000, confirmations: -1, max_outstanding: 500, note_wait_ms: 30000}')
SHX=$(echo "$SHC" | b64)
: > "$LOG"
"$SEEDCTL" apply yb-fast "$SHX" 2>"$T/err" || { cat "$T/err"; fail "apply with the private routes"; }
rk=$(cat "$X/secrets/receipt-key")
[[ "$rk" =~ ^[0-9a-f]{64}$ ]] && [ "$(stat -c %a "$X/secrets/receipt-key")" = 600 ] && [ "$(stat -c %a "$X/facilitator.json")" = 400 ] \
  && jq -e --arg rk "$rk" '.receiptKey == $rk and .issuedAddressRegistryPath == "/shielded/issued.json" and .shieldedMethods == ["sapling-proof"] and .saplingNoteWaitMs == 30000 and .confirmations == {minimum: -1, maximum: 1}' "$X/facilitator.json" >/dev/null \
  || fail "the facilitator's private setup: the receipt key (made here, private), the shared registry: $(jq -c 'del(.rpc, .apiKey, .receiptKey)' "$X/facilitator.json")"
! grep -rq "$rk" "$O" "$LOG" || fail "the receipt key reached a rendered file or a command line"
[ -s "$X/zbase" ] && [ "$(cat "$X/zbase")" != "$(cat "$X/zaddr")" ] && [ "$(cat "$X/owned")" = "$(cat "$X/payto") $(cat "$X/zaddr") $(cat "$X/zbase")" ] \
  || fail "the private routes' own base address, checked as the wallet's: $(cat "$X/owned" 2>/dev/null)"
grep -qx 'API_ISSUED_REGISTRY=/shielded/issued.json' "$X/api.env" && grep -qx "API_SAPLING_BASE_ADDRESS=$(cat "$X/zbase")" "$X/api.env" && grep -qx 'API_SHIELDED_CONFIRMATIONS=-1' "$X/api.env" \
  && grep -qx 'API_PRICE_SHIELDED_ZAT=20000' "$X/api.env" && grep -qx 'API_SHIELDED_MAX_OUTSTANDING=500' "$X/api.env" || fail "the API's private routes: $(sed 's/=.*//' "$X/api.env" | tr '\n' ' ')"
[ "$(stat -c %a "$X/shielded")" = 2770 ] && [ "$(grep -c 'group_add: \["2011"\]' "$c")" = 2 ] && [ "$(grep -cF "$X/shielded:/shielded" "$c")" = 2 ] \
  && awk '/^  (faucet|x402proxy|ycashd):$/ { s = 1 } /^  (api|facilitator):$/ { s = 0 } s && /shielded|group_add/ { bad = 1 } END { exit bad }' "$c" \
  || fail "the registry directory: the API and the facilitator only, by their common group: $(grep -n -e shielded -e group_add "$c")"
s=$("$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -r .x402.privateBase)" = "$(cat "$X/zbase")" ] || fail "status names the private routes' base: $s"
"$SEEDCTL" apply yb-fast "$SHX" 2>/dev/null && [ "$(cat "$X/secrets/receipt-key")" = "$rk" ] || fail "the receipt key is kept across applies"
ok "the private routes: their own base address, a receipt key made on the host and kept, the registry shared by the API and the facilitator alone"
if FAKE_NOTMINE=z "$SEEDCTL" apply yb-fast "$SHX" 2>"$T/err"; then fail "a base address the wallet cannot spend accepted"; fi
grep -q "the private routes' base address ytestsapling1fakeprv.* (NET/x402/zbase)" "$T/err" && ! grep -q 'container_name: x402api-' "$c" || fail "a base address not the wallet's: $(cat "$T/err")"
"$SEEDCTL" apply yb-fast "$SHX" 2>/dev/null && grep -q 'container_name: x402api-yb-fast' "$c" || fail "the API returns once the wallet holds the base again"
for bad in '.x402.shielded.confirmations = 2' '.x402.shielded.confirmations = -2' '.x402.shielded.price_zat = 0' '.x402.shielded.note_wait_ms = 70000' '.x402.shielded.max_outstanding = 0'; do
  BADX=$(echo "$SHC" | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADX" 2>/dev/null; then fail "private routes accepted $bad"; fi
done
"$SEEDCTL" apply yb-fast "$X4" 2>/dev/null && ! grep -q '^API_ISSUED_REGISTRY=' "$X/api.env" && ! grep -q -e group_add -e '/shielded' "$c" && ! jq -e 'has("receiptKey")' "$X/facilitator.json" >/dev/null \
  && [ "$(cat "$X/owned")" = "$(cat "$X/payto") $(cat "$X/zaddr")" ] || fail "the private routes turned off again"
ok "the private routes refuse a policy deeper than the facilitator settles, bad prices and limits; a base the wallet cannot spend stops the API; off again cleanly"
: > "$LOG"
"$SEEDCTL" apply yb-fast "$FAST" 2>/dev/null
grep -q 'network_mode: host' "$c" && ! grep -q x402proxy "$c" && grep -q 'docker rm -f facilitator-yb-fast x402api-yb-fast faucet-yb-fast x402proxy-yb-fast' "$LOG" && [ "$("$SEEDCTL" status yb-fast | jq 'has("x402")')" = false ] && [ -s "$X/zaddr" ] || fail "an x402 removed from the config"
ok "an x402 removed from the config: its containers go, its files stay"
# 12b. price attestor seats (README "The attestors"): one agent per seat and a subscribe agent beside
#      the node, the node keeps its wallet; a seat's private conf; status and health; a reset keeps
#      the wallet and the guard; key import refuses an unconfigured key; the light backend has no node
cp "$here/../files/seedctl-attest" "$O/seedctl-attest"
AIMG=ghcr.io/example/ycash-attest@sha256:4444444444444444444444444444444444444444444444444444444444444444
K3=020000000000000000000000000000000000000000000000000000000000000003
K6=030000000000000000000000000000000000000000000000000000000000000006
ATT=$(echo "$FAST" | base64 -d | jq -c --arg i "$AIMG" --arg k3 "$K3" --arg k6 "$K6" \
  '.attestors = {image: $i, backend: "node", lightwalletd: [], seats: [{seq: 3, memberkey: $k3}, {seq: 6, memberkey: $k6}], every_blocks: 10, heartbeat_blocks: 576, peers: ["aa00000000000000000000000000000000000000000000000000000000000000"], relays: [], cancel: true, subscribe: true, mem_limit_mb: 128}' | b64)
rm -rf "$D/yb-fast"; : > "$LOG"
"$SEEDCTL" apply yb-fast "$ATT" 2>"$T/err" || { cat "$T/err"; fail "apply with attestors"; }
c="$O/net/yb-fast/compose.yaml"; A="$D/yb-fast/attest"
grep -q 'container_name: attest-3-yb-fast' "$c" && grep -q 'container_name: attest-6-yb-fast' "$c" && grep -q 'container_name: attsub-yb-fast' "$c" && grep -qF "image: $AIMG" "$c" || fail "one agent per seat and a subscribe agent: $(cat "$c")"
grep -q 'user: "2006:2006"' "$c" && grep -qF "\"$A/seat-3.toml:/etc/yellowback-attest/host.toml:ro\", \"$A/seat-3:/var/lib/yellowback-attest\"" "$c" && grep -q 'command: \["attest"\]' "$c" && grep -q 'command: \["subscribe"\]' "$c" || fail "the agents: uid 2006, the seat's conf read-only, its state directory"
[ "$(stat -c %a "$A/seat-3.toml" 2>/dev/null || stat -f %Lp "$A/seat-3.toml")" = 400 ] && grep -q '^seq = 3$' "$A/seat-3.toml" && grep -q '^rpc_url = "http://127.0.0.1:18832"$' "$A/seat-3.toml" && grep -q '^kind = "iroh"$' "$A/seat-3.toml" && grep -qF 'peers = ["aa00000000000000000000000000000000000000000000000000000000000000"]' "$A/seat-3.toml" || fail "seat 3's conf: $(cat "$A/seat-3.toml")"
! grep -q -- '-disablewallet' "$O/net/yb-fast/node.env" || fail "an attestor host's node keeps its wallet"
ok "attestors: one agent per seat (uid 2006, its private conf, its state) and a subscribe agent beside a node that keeps its wallet"
echo '{"'"$K3"'":"smSeat3AddressSeat3AddressSeat3Add","'"$K6"'":"smSeat6AddressSeat6AddressSeat6Add"}' > "$A/keys.json"
s=$(FAKE_PUBKEY=$K3 "$SEEDCTL" status yb-fast | jq -c .attestors)
[ "$(jq -r '.yellowback, .armed, (.mine | length), (.mine[0].keyHeld), .mine[0].lastStatementAge, .mine[1].lastStatementAge, (.others[0].seq), .walletZat' <<<"$s" | tr '\n' ' ')" = "live true 2 true 4 30 9 150000000 " ] || fail "status attestors: $s"
ok "status: per seat its agent, key, member record and the age of its last statement; the set's other members; the fee wallet"
if FAKE_PUBKEY=$K3 "$SEEDCTL" attest-health yb-fast >/dev/null 2>"$T/err"; then fail "health passed with a stale seat"; fi
grep -q 'seat 6: last statement 30 blocks old (max 22)' "$T/err" && grep -q 'seat 6: key not held here' "$T/err" || fail "health: $(cat "$T/err")"
FAKE_AGE6=5 FAKE_PUBKEY=$K3 "$SEEDCTL" attest-health yb-fast 40 >/dev/null 2>"$T/err" && fail "health passed although seat 6's key is not held" || true
ok "attest-health: fails on a stale statement and on a key this host does not hold"
printf '{"network":"testnet-yb-fast","setid":"ab","seat":9,"memberkey":"%s","address":"smNthrAddressNthrAddressNthrAddres","wif":"cSomeWifSomeWifSomeWifSomeWifSomeWifSomeWifSomeWifSom"}' 020000000000000000000000000000000000000000000000000000000000000009 > "$T/seat9.json"
if "$SEEDCTL" attest-import yb-fast "$T/seat9.json" 2>"$T/err"; then fail "imported a key not configured here"; fi
grep -q 'is not one of this host.s configured seats' "$T/err" && [ -s "$T/seat9.json" ] || fail "an unconfigured key: $(cat "$T/err")"
printf '{"network":"testnet-yb-fast","setid":"ab","seat":1,"memberkey":"%s","address":"smSeat3AddressSeat3AddressSeat3Add","wif":"cSomeWifSomeWifSomeWifSomeWifSomeWifSomeWifSomeWifSom"}' "$K3" > "$T/seat3.json"
FAKE_PUBKEY=$K3 "$SEEDCTL" attest-import yb-fast "$T/seat3.json" 2>"$T/err" || { cat "$T/err"; fail "import a configured seat's key"; }
[ ! -e "$T/seat3.json" ] && grep -q 'cSomeWif' "$LOG.wif" && ! grep -q 'cSomeWif' "$LOG" || fail "the key goes to importprivkey on stdin, never on a command line, and the file is deleted"
ok "attest-import: refuses a key that is not one of this host's seats; imports a seat's key through stdin and deletes the file"
N="$D/yb-fast/node"; mkdir -p "$N/testnet-yb-fast/yellowback"; echo wallet > "$N/testnet-yb-fast/wallet.dat"; echo guard > "$N/testnet-yb-fast/yellowback/attest-signed.dat"; echo blk > "$N/testnet-yb-fast/blk.dat"
"$SEEDCTL" reset yb-fast "$ATT" 2>/dev/null || fail "reset an attestor host"
[ "$(cat "$N/testnet-yb-fast/wallet.dat")" = wallet ] && [ "$(cat "$N/testnet-yb-fast/yellowback/attest-signed.dat")" = guard ] && [ ! -e "$N/testnet-yb-fast/blk.dat" ] && [ ! -e "$A/keep" ] || fail "a reset keeps the wallet and the signing guard, and only them"
ok "reset: the chain goes; the seat keys (wallet) and the signing guard stay"
ONE=$(echo "$ATT" | base64 -d | jq -c '.attestors.seats |= .[:1] | .attestors.subscribe = false' | b64)
: > "$LOG"; "$SEEDCTL" apply yb-fast "$ONE" 2>/dev/null || fail "apply with one seat"
! grep -q 'attest-6-yb-fast\|attsub-yb-fast' "$c" || fail "a seat no longer configured and the subscribe agent turned off leave the stack"
for bad in '.attestors.image = "ghcr.io/example/a:latest"' '.attestors.seats += [{"seq": 4, "memberkey": .attestors.seats[0].memberkey}]' '.attestors.seats[0].memberkey = "04abc"' \
           '.attestors.mock_price = "0.5"' '.attestors.bus = "/tmp/bus"' '.attestors.backend = "lightwalletd"' '.attestors.peers = ["x; rm -rf /"]' \
           '.pool = {"image": "ghcr.io/example/yolo@sha256:2222222222222222222222222222222222222222222222222222222222222222", "payout": "smFo5fMXqQU2CTMv97yXCu4kbcKbaooMRLb", "port": 3333, "status_port": 3334}'; do
  BADA=$(echo "$ATT" | base64 -d | jq -c "$bad" | b64)
  if "$SEEDCTL" apply yb-fast "$BADA" 2>/dev/null; then fail "attestors accepted $bad"; fi
done
ok "refuses attestors with an image by tag, a key twice, a bad key, the regtest knobs on a testnet, the light backend without endpoints, a bad peer, a pool beside them"
LIGHT=$(echo "$ATT" | base64 -d | jq -c '.prefix = null | .attestors.backend = "lightwalletd" | .attestors.lightwalletd = ["https://lw-a.example.org", "https://lw-b.example.org:9067"]' | b64)
rm -rf "$D/yb-fast" "$O/net/yb-fast"; : > "$LOG"
"$SEEDCTL" apply yb-fast "$LIGHT" 2>"$T/err" || { cat "$T/err"; fail "apply a light seat host"; }
! grep -q 'ycashd' "$c" && grep -q 'container_name: attest-3-yb-fast' "$c" && ! grep -q 'attsub' "$c" && grep -qF 'endpoints = ["https://lw-a.example.org", "https://lw-b.example.org:9067"]' "$D/yb-fast/attest/seat-3.toml" && ! grep -q rpc_password "$D/yb-fast/attest/seat-3.toml" && grep -q 'docker run --rm --network none' "$LOG" || fail "a light seat host: the agents alone, the [backend] table, the image checked first: $(cat "$c")"
ok "the lightwalletd backend: no node, the agents alone with [backend] (the image's check-config runs first)"
rm -rf "$D/yb-fast" "$O/net/yb-fast"

# 16. shared nodes (README "Shared nodes"): a node with rpc_serve (RPC and ZMQ on the private address
#     for the peered CIDRs, the configured credential); a pool and a lightwallet on a remote node
#     (node_remote: the relay in the node's place, no chain, RPC calls over HTTP with the credential on
#     stdin); a network whose hosts leave this one out is stopped and kept out of boot
rm -rf "$D/yb-fast" "$O/net/yb-fast"; : > "$LOG"
echo 'PRIVATE_IP=10.77.0.5' >> "$O/seed.env"
PW=sharedsharedsharedshared01
PW2=othersothersothersothers02
SRV=$(conf yb-fast fast 18833 18832 f77962d3 | jq -c --arg pw "$PW" --arg pw2 "$PW2" '.prefix = null | .zmq_port = 28332 | .rpc_serve = {cidrs: ["10.78.0.0/16", "10.79.0.0/16"], zmq: true, clients: [{name: "pool", user: "shared", password: $pw}, {name: "h0", user: "h0", password: $pw2}]}' | b64)
# an older config's shared credential in rpc.env is replaced by the node's own
(umask 077; mkdir -p "$D/yb-fast"; printf 'YCASHD_RPC_USER=shared\nYCASHD_RPC_PASSWORD=%s\n' "$PW" > "$D/yb-fast/rpc.env")
"$SEEDCTL" apply yb-fast "$SRV" 2>"$T/err" || { cat "$T/err"; fail "apply a shared node"; }
e="$O/net/yb-fast/node.env"; ra="$D/yb-fast/rpcauth.env"
salt=$(printf 'rpcauth:yb-fast:shared' | openssl dgst -sha256 -r | cut -c1-32)
mac=$(printf '%s' "$PW" | openssl dgst -sha256 -hmac "$salt" -r | cut -d' ' -f1)
grep -qx 'YCASHD_RPC_ALLOWIP=127.0.0.1 10.78.0.0/16 10.79.0.0/16' "$e" && grep -qx 'YCASHD_RPC_BIND=127.0.0.1' "$e" && grep -q -- ' -rpcbind=10.77.0.5 ' "$e" \
  && grep -q -- '-zmqpubhashblock=tcp://10.77.0.5:28332' "$e" && grep -qx 'YCASHD_RPC_USER=seed' "$D/yb-fast/rpc.env" && ! grep -qF -- "$PW" "$D/yb-fast/rpc.env" \
  && grep -qxF "YCASHD_CONF_EXTRA='rpcauth=shared:$salt\$$mac" "$ra" && grep -q '^rpcauth=h0:[0-9a-f]\{32\}\$[0-9a-f]\{64\}.$' "$ra" && ! grep -qF -e "$PW" -e "$PW2" "$ra" \
  && grep -qF "$ra" "$O/net/yb-fast/compose.yaml" && [ "$(stat -c %a "$ra")" = 600 ] \
  && [ "$(stat -c %a "$D/yb-fast/rpc.env")" = 600 ] && [ "$(stat -c %a "$D/yb-fast/applied.json")" = 600 ] || fail "a shared node: RPC and ZMQ on the private address for the peered CIDRs, its own credential, one rpcauth login per client: $(cat "$e" "$ra")"
# revoking one client: its entry removed, the other's line unchanged
h0=$(grep '^rpcauth=h0:' "$ra")
"$SEEDCTL" apply yb-fast "$(echo "$SRV" | base64 -d | jq -c '.rpc_serve.clients |= map(select(.name != "pool"))' | b64)" 2>/dev/null || fail "apply a shared node without one client"
! grep -q 'rpcauth=shared:' "$ra" && grep -qxF "YCASHD_CONF_EXTRA='$h0" "$ra" || fail "revoking one client: its login gone, the other kept: $(cat "$ra")"
for bad in '.rpc_serve.cidrs = ["0.0.0.0/0"]' '.rpc_serve.cidrs = ["203.0.113.0/24"]' '.rpc_serve.clients[0].password = "short"' '.rpc_serve.clients[0].user = "a b"' '.rpc_serve.clients[0].user = "seed"' '.rpc_serve.clients[1].user = "shared"' '.rpc_serve.clients = []'; do
  if "$SEEDCTL" apply yb-fast "$(echo "$SRV" | base64 -d | jq -c "$bad" | b64)" 2>/dev/null; then fail "rpc_serve accepted $bad"; fi
done
ok "rpc_serve: RPC bound to the private address too, admitted from the peered CIDRs only, ZMQ there, one rpcauth login per client (one revoked alone); public ranges refused"

# a shared node given the indexes from a testnet bundle in parts (reset): its wallets are kept aside
# and return; the chain is the bundle's; a second reset with wallets still aside is refused
rm -rf "$D/yb-fast" "$O/net/yb-fast" "$D/snapshot-cache"; : > "$LOG"
S2="$T/snap2"; mkdir -p "$S2/src/data/testnet3/blocks/index" "$S2/src/data/testnet3/insight-index" "$S2/out"
echo fastblk > "$S2/src/data/testnet3/blocks/blk00000.dat"; echo ins > "$S2/src/data/testnet3/insight-index/000003.ldb"
tar -czf "$S2/whole.tar.gz" -C "$S2/src" data
split -b 64 -d -a 3 "$S2/whole.tar.gz" "$S2/out/ycash6-testnet-yb-fast-540000-full-insight.tar.gz."
[ -e "$S2/out/ycash6-testnet-yb-fast-540000-full-insight.tar.gz.001" ] || fail "the test bundle has fewer than two parts"
(cd "$S2/out" && sha256sum ycash6-testnet-yb-fast-540000-full-insight.tar.gz.* > SHA256SUMS)
SNSRV=$(echo "$SRV" | base64 -d | jq -c --arg pin "$(sha256sum "$S2/out/SHA256SUMS" | cut -d' ' -f1)" '.insight = true
  | .snapshot = {base_url: "https://snapshots.example.org/testnet-yb-fast-insight/540000/", sums_sha256: $pin, tarball: "ycash6-testnet-yb-fast-540000-full-insight.tar.gz", height: 540000}' | b64)
N="$D/yb-fast/node"; mkdir -p "$N/testnet3/blocks" "$N/export"
echo oldblk > "$N/testnet3/blocks/blk00000.dat"; echo pool > "$N/testnet3/wallet.dat"; echo faucet > "$N/testnet3/wallet-x402.dat"; echo exp > "$N/export/faucet1"
FAKE_SNAP_DIR="$S2/out" "$SEEDCTL" apply yb-fast "$SNSRV" 2>"$T/err" || { cat "$T/err"; fail "apply a shared node with a snapshot over a chain"; }
grep -q 'datadir holds a chain' "$T/err" && [ "$(cat "$N/testnet3/blocks/blk00000.dat")" = oldblk ] || fail "apply alone leaves an existing chain: $(cat "$T/err")"
FAKE_SNAP_DIR="$S2/out" "$SEEDCTL" reset yb-fast "$SNSRV" 2>"$T/err" || { cat "$T/err"; fail "reset a shared node onto a snapshot"; }
[ "$(cat "$N/testnet3/blocks/blk00000.dat")" = fastblk ] && [ -e "$N/testnet3/insight-index/000003.ldb" ] && [ "$(cat "$N/snapshot/RESTORED")" = 540000 ] \
  && [ "$(cat "$N/testnet3/wallet.dat")" = pool ] && [ "$(cat "$N/testnet3/wallet-x402.dat")" = faucet ] && [ "$(cat "$N/export/faucet1")" = exp ] && [ ! -e "$D/yb-fast/wallet-keep" ] \
  && [ -z "$(find "$D/snapshot-cache/yb-fast" -name '*.tar.gz.*')" ] && ! grep -q -- '-loadblock' "$O/net/yb-fast/node.env" || fail "reset: the bundle's chain from its parts, the wallets and the export back, the parts deleted: $(find "$N" "$D/yb-fast" -maxdepth 3 | sort; cat "$T/err")"
mkdir -p "$D/yb-fast/wallet-keep/testnet3"; echo stale > "$D/yb-fast/wallet-keep/testnet3/wallet.dat"
if FAKE_SNAP_DIR="$S2/out" "$SEEDCTL" reset yb-fast "$SNSRV" 2>"$T/err"; then fail "reset with wallets still aside"; fi
grep -q "still holds wallets" "$T/err" && [ "$(cat "$N/testnet3/wallet.dat")" = pool ] && [ "$(cat "$N/testnet3/blocks/blk00000.dat")" = fastblk ] || fail "a second reset with wallets aside: refused before deleting anything: $(cat "$T/err")"
rm -rf "$D/yb-fast/wallet-keep"
ok "a shared node onto a testnet bundle in parts by reset: every part checked, the chain replaced, wallet.dat, wallet-*.dat and the export kept; a reset with wallets still aside refused"

rm -rf "$D/yb-fast" "$O/net/yb-fast"; : > "$LOG"
RELAY="docker.io/envoyproxy/envoy@sha256:7777777777777777777777777777777777777777777777777777777777777777"
RPOOL=$(echo "$POOLED" | base64 -d | jq -c --arg pw "$PW" --arg r "$RELAY" '.prefix = null | .node_remote = {host: "10.77.0.5", rpc_port: 18832, relay_image: $r, user: "shared", password: $pw}' | b64)
"$SEEDCTL" apply yb-fast "$RPOOL" 2>"$T/err" || { cat "$T/err"; fail "apply a pool on a remote node"; }
c="$O/net/yb-fast/compose.yaml"; ry="$O/net/yb-fast/relay.yaml"
grep -q "image: $RELAY" "$c" && grep -q 'container_name: ycashd-yb-fast' "$c" && grep -q 'network_mode: host' "$c" && ! grep -q 'ghcr.io/example/ycashd' "$c" && ! grep -q '/var/lib/ycash' "$c" \
  && grep -q 'container_name: yolo-yb-fast' "$c" && [ ! -e "$O/net/yb-fast/node.env" ] && [ ! -e "$D/yb-fast/node/prefix" ] && ! grep -q '^restore ' "$LOG" || fail "a remote pool: the relay in the node's place, yolo, no chain: $(cat "$c")"
grep -q 'address: "127.0.0.1", port_value: 18832' "$ry" && grep -q 'address: "10.77.0.5", port_value: 18832' "$ry" && ! grep -q zmq "$ry" && grep -qx 'rpcconnect=127.0.0.1' "$D/yb-fast/pool.conf" && grep -qx "rpcpassword=$PW" "$D/yb-fast/pool.conf" \
  && grep -qx 'iptables -I OUTPUT 1 -d 169.254.169.254/32 -m owner --uid-owner 2013 -j REJECT' "$LOG" || fail "the relay on loopback to the remote node, yolo on it with the shared credential: $(cat "$ry")"
s=$("$SEEDCTL" status yb-fast)
[ "$(echo "$s" | jq -c '[.blocks, .peers, .inbound]')" = '[600000,3,1]' ] && echo "$s" | jq -e '.image | startswith("relay to 10.77.0.5")' >/dev/null || fail "status through the remote node: $s"
grep -q 'http://10.77.0.5:18832/' "$LOG" && ! grep -q -- "$PW" "$LOG" && grep -qF "user = \"shared:$PW\"" "$LOG.curlin" || fail "RPC calls go to the remote node, the credential on curl's stdin only"
for bad in '.node_remote.host = "203.0.113.5"' '.node_remote.relay_image = "envoy:latest"' '.node_remote.password = "x"'; do
  if "$SEEDCTL" apply yb-fast "$(echo "$RPOOL" | base64 -d | jq -c "$bad" | b64)" 2>/dev/null; then fail "node_remote accepted $bad"; fi
done
ok "node_remote: the pool on the relay (loopback) to the remote node; no chain or prefix; status and calls over the private network; bad values refused"
# a host's own login on its remote node (auth_per_seed, a Yugen mailbox pair)
"$SEEDCTL" apply yb-fast "$(echo "$RPOOL" | base64 -d | jq -c --arg s seed-0 --arg pw "$PW2" '.node_remote.user = "" | .node_remote.password = "" | .node_remote.auth_per_seed = {($s): {user: "h0", password: $pw}}' | b64)" 2>/dev/null || fail "apply with a per-host login"
grep -qx 'YCASHD_RPC_USER=h0' "$D/yb-fast/rpc.env" && grep -qx "rpcpassword=$PW2" "$D/yb-fast/pool.conf" || fail "auth_per_seed: this host's own login"
if "$SEEDCTL" apply yb-fast "$(echo "$RPOOL" | base64 -d | jq -c --arg pw "$PW2" '.node_remote.user = "" | .node_remote.password = "" | .node_remote.auth_per_seed = {"other-host": {user: "h1", password: $pw}}' | b64)" 2>/dev/null; then fail "applied with no login for this host"; fi
"$SEEDCTL" apply yb-fast "$RPOOL" 2>/dev/null || fail "re-apply the pool on a remote node"
ok "node_remote: a host's own login (auth_per_seed); no login for this host refused"

# the hosts list: a network applied here, then configured for other hosts only
OTHER=$(echo "$RPOOL" | base64 -d | jq -c '.hosts = ["seed-1"]' | b64)
"$SEEDCTL" apply yb-fast "$OTHER" 2>/dev/null || fail "apply a network for another host"
[ ! -e "$D/yb-fast/applied.json" ] && [ -e "$D/yb-fast/left.json" ] && grep -q '^down ycash-yb-fast' "$LOG" || fail "a network for other hosts: stopped, out of boot"
ok "hosts: a network for other hosts only is stopped here, its data kept, out of boot"
rm -rf "$D/yb-fast" "$O/net/yb-fast"; : > "$LOG"

RLW=$(echo "$LWC" | jq -c --arg pw "$PW" --arg r "$RELAY" '.prefix = null | .node_remote = {host: "10.77.0.6", rpc_port: 18832, relay_image: $r, user: "shared", password: $pw}' | b64)
"$SEEDCTL" install-files "$T/hfl.json" 2>/dev/null || fail "install-files: seedctl-lightwallet"
"$SEEDCTL" apply yb-fast "$RLW" 2>"$T/err" || { cat "$T/err"; fail "apply a lightwallet on a remote node"; }
grep -q "image: $RELAY" "$c" && grep -q 'ipv4_address: "172.31.252.11"' "$c" && ! grep -q 'network_mode: host' "$c" && grep -q 'container_name: lightwalletd-yb-fast' "$c" \
  && grep -q 'address: "0.0.0.0", port_value: 18832' "$ry" && grep -q 'address: "10.77.0.6", port_value: 18832' "$ry" && grep -qx 'rpcbind=172.31.252.11' "$D/yb-fast/lightwallet/lightwalletd.conf" \
  && grep -qx "rpcpassword=$PW" "$D/yb-fast/lightwallet/lightwalletd.conf" || fail "a remote lightwallet: the relay at the node's backend address, lightwalletd at once: $(cat "$c")"
ok "node_remote: a lightwallet's relay on its backend network at the node's address; lightwalletd starts at once (no import)"
rm -rf "$D/yb-fast" "$O/net/yb-fast"
grep -v '^PRIVATE_IP=' "$O/seed.env" > "$O/seed.env.new"; mv -f "$O/seed.env.new" "$O/seed.env"

# 15. a mainnet lightwallet (profile main) restored from a state bundle: SHA256SUMS against the pin,
#     the tarball against SHA256SUMS, extracted into the datadir before the node starts; lightwalletd
#     without --yellowback, at once (no prefix import); refusals; a datadir with a chain is kept
: > "$LOG"; rm -rf "$D/main" "$O/net/main" "$D/snapshot-cache"
S="$T/snap"; mkdir -p "$S/src/main/blocks/index" "$S/src/main/chainstate" "$S/out"
echo blk > "$S/src/main/blocks/blk00000.dat"; echo idx > "$S/src/main/blocks/index/000001.ldb"; echo cs > "$S/src/main/chainstate/000002.ldb"
tar -czf "$S/out/ycash6-main-3100949-full-insight.tar.gz" -C "$S/src" main
echo '{"height":3100949}' > "$S/out/manifest.json"
(cd "$S/out" && sha256sum manifest.json ycash6-main-3100949-full-insight.tar.gz > SHA256SUMS)
SPIN=$(sha256sum "$S/out/SHA256SUMS" | cut -d' ' -f1)
MLC=$(jq -cn --argjson lw "$(echo "$LWC" | jq -c '.lightwallet')" --arg pin "$SPIN" '{
  name: "main", profile: "main", network: "mainnet", image: "ghcr.io/example/ycashd@sha256:0000000000000000000000000000000000000000000000000000000000000000",
  p2p_port: 8833, rpc_port: 8832, node_args: "", dnsseed: true,
  extra_args: "-dbcache=450 -maxconnections=16 -disablewallet -listen=0 -addnode=peer.example.org:8833",
  peers: ["192.0.2.10:8833"], prefix: null, insight: true,
  snapshot: {base_url: "https://snapshots.example.org/main-insight/3100949/", sums_sha256: $pin, tarball: "ycash6-main-3100949-full-insight.tar.gz", height: 3100949},
  lightwallet: ($lw + {yellowback: false})}')
ML=$(echo "$MLC" | b64)
if FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$(echo "$MLC" | jq -c '.lightwallet.yellowback = true' | b64)" 2>/dev/null; then fail "applied a mainnet lightwallet with yellowback"; fi
if FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$(echo "$MLC" | jq -c 'del(.lightwallet.yellowback)' | b64)" 2>/dev/null; then fail "applied a mainnet lightwallet without yellowback false"; fi
if FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$(echo "$MLC" | jq -c '.snapshot.base_url = "http://snapshots.example.org/x/"' | b64)" 2>/dev/null; then fail "applied a snapshot over plain HTTP"; fi
if FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$(echo "$MLC" | jq -c '.snapshot.tarball = "../x.tar.gz"' | b64)" 2>/dev/null; then fail "applied a snapshot tarball with a path"; fi
if FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$(echo "$MLC" | jq -c '.prefix = {base_url: "https://example.org/prefix", sums_sha256: "c7b55a2a6770df8108d910572cca2dbf643a0418eb0b2d556879928a43cbc403", last_height: 510247, network: "zcash-testnet", magic: "f77962d3"}' | b64)" 2>/dev/null; then fail "applied a snapshot beside a prefix"; fi
[ ! -e "$D/main/node/blocks" ] || fail "a refused config extracted something"
if FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$(echo "$MLC" | jq -c '.snapshot.sums_sha256 = "1111111111111111111111111111111111111111111111111111111111111111"' | b64)" 2>"$T/err"; then fail "applied a snapshot whose SHA256SUMS does not match the pin"; fi
grep -q 'does not match the pin' "$T/err" && [ ! -e "$D/main/node/blocks" ] && [ ! -e "$O/net/main/compose.yaml" ] || fail "a wrong pin: refused, nothing extracted, nothing started: $(cat "$T/err")"
cp "$S/out/ycash6-main-3100949-full-insight.tar.gz" "$S/good.tar.gz"; echo tampered >> "$S/out/ycash6-main-3100949-full-insight.tar.gz"
if FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$ML" 2>"$T/err"; then fail "applied a tampered snapshot tarball"; fi
grep -q 'does not match SHA256SUMS' "$T/err" && [ ! -e "$D/main/node/blocks" ] && [ ! -e "$D/snapshot-cache/main/ycash6-main-3100949-full-insight.tar.gz" ] || fail "a tampered tarball: refused, deleted, nothing extracted: $(cat "$T/err")"
mv -f "$S/good.tar.gz" "$S/out/ycash6-main-3100949-full-insight.tar.gz"
ok "a mainnet lightwallet: yellowback on mainnet, plain HTTP, a path in the tarball's name, a snapshot beside a prefix, a wrong pin and a tampered tarball refused, nothing extracted"
: > "$LOG"
FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$ML" 2>"$T/err" || { cat "$T/err"; fail "apply a mainnet lightwallet from a snapshot"; }
N="$D/main/node"; c="$O/net/main/compose.yaml"; e="$O/net/main/node.env"
[ "$(cat "$N/blocks/blk00000.dat")" = blk ] && [ -e "$N/blocks/index/000001.ldb" ] && [ -e "$N/chainstate/000002.ldb" ] && [ "$(cat "$N/snapshot/RESTORED")" = 3100949 ] && [ ! -e "$N/snapshot/stage" ] && [ ! -e "$N/main" ] \
  && [ ! -e "$D/snapshot-cache/main/ycash6-main-3100949-full-insight.tar.gz" ] || fail "the snapshot extracted into the datadir's root, the tarball deleted: $(find "$N" "$D/snapshot-cache" | sort)"
grep -qx 'YCASHD_NETWORK=mainnet' "$e" && grep -qx 'YCASHD_INSIGHT=1' "$e" && grep -qx 'YCASHD_RPC_PORT=8832' "$e" && grep -q -- ' -listen=0 ' "$e" && grep -q -- '-addnode=peer.example.org:8833' "$e" && grep -q -- '-disablewallet' "$e" \
  && ! grep -q -- '-dnsseed=0' "$e" && ! grep -q -- '-testnet' "$e" && ! grep -q -- '-loadblock' "$e" && ! grep -q -- '-addnode=192.0.2.10' "$e" || fail "the mainnet node: indexes, mainnet RPC port, no listen, fixed peer, DNS seeds on, no wallet: $(cat "$e")"
grep -q 'container_name: lightwalletd-main' "$c" && grep -q 'LWD_YELLOWBACK: "0"' "$c" && ! grep -q 'LWD_YELLOWBACK: "1"' "$c" && grep -qx 'rpcport=8832' "$D/main/lightwallet/lightwalletd.conf" || fail "lightwalletd at once, without --yellowback, on the mainnet RPC port: $(cat "$c")"
grep -q 'curl -fsSL --proto =https .* -o .*/SHA256SUMS https://snapshots.example.org/main-insight/3100949/SHA256SUMS' "$LOG" || fail "the bundle fetched over HTTPS only"
ok "a mainnet lightwallet: the snapshot checked and extracted into the datadir before the node starts; lightwalletd without --yellowback at once"
: > "$LOG"
FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$ML" 2>/dev/null || fail "re-apply the mainnet lightwallet"
! grep -q 'snapshots.example.org' "$LOG" || fail "a restored datadir downloads nothing again"
rm -f "$N/snapshot/RESTORED"; : > "$LOG"
FAKE_SNAP_DIR="$S/out" "$SEEDCTL" apply main "$ML" 2>"$T/err" || fail "apply on a datadir with a chain"
grep -q 'datadir holds a chain' "$T/err" && ! grep -q 'snapshots.example.org' "$LOG" || fail "a datadir with a chain is left alone"
ok "a mainnet lightwallet: a restored datadir, or one holding a chain, is never restored again"
"$SEEDCTL" stop main 2>/dev/null; rm -rf "$D/main" "$O/net/main" "$D/snapshot-cache"; : > "$LOG"

# 13. a host without the prefix tools (an instance made by this module revision, its root without
#     the host_files output): an empty datadir refuses at once, nothing is fetched
rm -f "$O/prefix-restore.sh"; rm -rf "$D/yb-slow" "$D/prefix-cache"; : > "$LOG"
if "$SEEDCTL" apply yb-slow "$SLOW" 2>"$T/err"; then fail "applied without the prefix tools"; fi
grep -q 'prefix-restore.sh is missing: the prefix tools come with the module.s host_files output' "$T/err" && ! grep -q '^restore ' "$LOG" || fail "no prefix tools: $(cat "$T/err")"
ok "no prefix tools on the host: refused at once, with the reason"
echo "seedctl: all checks passed"
