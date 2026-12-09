#!/bin/bash
# shellcheck disable=SC2015  # `a && b || fail`: fail exits, so it is the if-then-else it reads as
# Offline test of files/seedctl-yugen's bundler wallet route (yugen.bundler.wallet; yugen-bundler
# docs/open-wallet-route.md): the config check, the bundler's wallet flags, the Caddyfile's /wallet
# route and the proxy's per-address connection limit (a fake iptables keeps the rules in a file).
# Run: infra/testnet-seeds/nodes/tests/seedctl-yugen.sh   (make seeds-validate runs it)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; }
mkdir -p "$T/bin"
# iptables: -I adds a rule, -D removes it, -C finds it, -S lists them (as -A lines)
cat > "$T/bin/iptables" <<'FAKE'
#!/bin/bash
R=$RULES; touch "$R"; echo "iptables $*" >> "$LOG"
case "$1" in
  -I) c=$2; shift 3; echo "-A $c $*" >> "$R" ;;
  -D) c=$2; shift 2; grep -vxF -- "-A $c $*" "$R" > "$R.n" || true; mv "$R.n" "$R" ;;
  -C) c=$2; shift 2; grep -qxF -- "-A $c $*" "$R" ;;
  -S) grep -F -- "-A $2 " "$R" || true ;;
esac
FAKE
chmod +x "$T/bin/iptables"
export PATH="$T/bin:$PATH" RULES="$T/rules" LOG="$T/log"

export SEED_NAME=seed-0
cfg() { jq -r "$2" "$1"; }
die() { echo "die: $*" >&2; return 1; }
# shellcheck source=/dev/null
. "$here/../files/seedctl-yugen"

D64=$(printf '1%.0s' $(seq 64))
conf() { # file wallet-json
  jq -n --arg d "x/y@sha256:$D64" --argjson w "$2" '{network: "testnet", yugen: {tools_image: $d, proxy_image: $d,
    bplan: {base_url: "https://example.org/p/", sums_sha256: "'"$D64"'"},
    bundler: {hostname: "bundler.example.org", auth: "prover:abcdefghijklmnopqrstuvwxyz0123", activation_height: 600000, port: 18240,
      max_bundle: 4, sub_leaves: 4, per_block: 4, b2workers: 0, b2timeout_s: 600, mem_limit_mb: 24576, network: 1, wallet: $w}}}' > "$1"
}
W='{"port":18241,"rate_per_s":2,"burst":30,"submit_cost":10,"pending":4,"inflight":16,"conn_rate_limit":120}'

# 1. with the wallet route: valid; the flags; the Caddyfile's /wallet; one connection-limit rule
conf "$T/w.json" "$W"
yugen_check "$T/w.json" yb-fast || fail "a valid wallet route refused"
o=$(yg_bundler_opts "$T/w.json")
[ "$o" = ', "--wallet-listen", "127.0.0.1:18241", "--wallet-trust-forwarded", "--wallet-rate", "2", "--wallet-burst", "30", "--wallet-submit-cost", "10", "--wallet-pending", "4", "--wallet-inflight", "16"' ] || fail "wallet flags: $o"
cf=$(yugen_caddyfile yb-fast "$T/w.json")
grep -q $'^\thandle /wallet {$' <<<"$cf" && grep -q $'^\t\treverse_proxy 127.0.0.1:18241 {$' <<<"$cf" && grep -q $'^\t\t\tmax_size 4MB$' <<<"$cf" || fail "no /wallet route: $cf"
grep -q $'^\t\t\tread_header 10s$' <<<"$cf" && grep -q $'^\t\t\tread_body 300s$' <<<"$cf" && grep -q $'^\treverse_proxy 127.0.0.1:18240 {$' <<<"$cf" && grep -q $'^\t\tmax_size 64MB$' <<<"$cf" || fail "the provers' route changed: $cf"
yugen_conn_limit yb-fast "$T/w.json"
yugen_conn_limit yb-fast "$T/w.json"
[ "$(cat "$RULES")" = "-A INPUT -p tcp --dport 443 -m conntrack --ctstate NEW -m hashlimit --hashlimit-above 120/minute --hashlimit-burst 240 --hashlimit-mode srcip --hashlimit-name ybundler-yb-fast -j DROP" ] || fail "rule: $(cat "$RULES")"
[ "$(grep -c -- '^iptables -I' "$LOG")" = 1 ] || fail "the unchanged rule was inserted again"
ok "wallet route: flags, /wallet in the Caddyfile, one connection limit"

# 2. a changed limit replaces the rule
conf "$T/w2.json" "$(jq -c '.conn_rate_limit = 30' <<<"$W")"
yugen_conn_limit yb-fast "$T/w2.json"
[ "$(wc -l < "$RULES" | tr -d ' ')" = 1 ] && grep -q -- '--hashlimit-above 30/minute --hashlimit-burst 60 ' "$RULES" || fail "changed limit: $(cat "$RULES")"
ok "a changed connection limit replaces the old rule"

# 3. without the route: the command and the Caddyfile as before, the rule removed
conf "$T/n.json" null
yugen_check "$T/n.json" yb-fast || fail "a bundler without a wallet route refused"
o=$(yg_bundler_opts "$T/n.json"); [ -z "$o" ] || fail "flags without a wallet route: $o"
cf=$(yugen_caddyfile yb-fast "$T/n.json"); ! grep -q '/wallet' <<<"$cf" || fail "a /wallet route without the option"
yugen_conn_limit yb-fast "$T/n.json"
[ ! -s "$RULES" ] || fail "the rule stayed: $(cat "$RULES")"
ok "no wallet route: as before, the connection limit removed"

# 4. refusals
for bad in '.port = 18240' '.submit_cost = 31' '.rate_per_s = 0' '.pending = 0' '.inflight = 257' '.conn_rate_limit = 1.5' '.port = 80'; do
  conf "$T/b.json" "$(jq -c "$bad" <<<"$W")"
  ! yugen_check "$T/b.json" yb-fast 2>/dev/null || fail "accepted: $bad"
done
ok "bad wallet values refused"

# 5. the bundle size bound: max_bundle and min_deliver_transfers up to 4096 (yugen-bundlerd's default)
conf "$T/m.json" "$W"
jq '.yugen.bundler.max_bundle = 1500 | .yugen.bundler.min_deliver_transfers = 100' "$T/m.json" > "$T/m2.json"
yugen_check "$T/m2.json" yb-fast || fail "max_bundle 1500 with min_deliver_transfers 100 refused"
for bad in '.yugen.bundler.max_bundle = 4097' '.yugen.bundler.min_deliver_transfers = 4097' '.yugen.bundler.sub_leaves = 65'; do
  jq "$bad" "$T/m.json" > "$T/m3.json"
  ! yugen_check "$T/m3.json" yb-fast 2>/dev/null || fail "accepted: $bad"
done
ok "max_bundle and min_deliver_transfers up to 4096; sub_leaves still at most 64"

# 6. the batch flags (submittransfers): left out at 0, rendered when set, bounded
jq '.yugen.bundler.batch_checks = 6 | .yugen.bundler.batch_body_max = 64000000' "$T/n.json" > "$T/b.json"
yugen_check "$T/b.json" yb-fast || fail "batch flags refused"
o=$(yg_bundler_opts "$T/b.json")
[ "$o" = ', "--batch-checks", "6", "--batch-body-max", "64000000"' ] || fail "batch flags: $o"
for bad in '.yugen.bundler.batch_body_max = 64000001' '.yugen.bundler.batch_max = 129' '.yugen.bundler.batch_checks = 17'; do
  jq "$bad" "$T/n.json" > "$T/b3.json"
  ! yugen_check "$T/b3.json" yb-fast 2>/dev/null || fail "accepted: $bad"
done
ok "batch flags: left out at 0, rendered when set, body at most 64000000 bytes (Caddy 64MB)"

# 7. admit first: --admit-first and --proof-checks only when admit_first is set, proof_checks bounded
jq '.yugen.bundler.proof_checks = 4' "$T/n.json" > "$T/a.json"
yugen_check "$T/a.json" yb-fast || fail "proof_checks refused"
[ "$(yg_bundler_opts "$T/a.json")" = '' ] || fail "proof_checks without admit_first rendered"
jq '.yugen.bundler.admit_first = true | .yugen.bundler.proof_checks = 4' "$T/n.json" > "$T/a.json"
yugen_check "$T/a.json" yb-fast || fail "admit_first refused"
o=$(yg_bundler_opts "$T/a.json")
[ "$o" = ', "--admit-first", "1", "--proof-checks", "4"' ] || fail "admit first: $o"
for bad in '.yugen.bundler.proof_checks = 17' '.yugen.bundler.admit_first = "yes"'; do
  jq "$bad" "$T/n.json" > "$T/a3.json"
  ! yugen_check "$T/a3.json" yb-fast 2>/dev/null || fail "accepted: $bad"
done
ok "admit first: flags rendered only with admit_first, proof_checks at most 16"

# 8. the planner and the persistent verifier: left out when unset, rendered when set, bounded
jq '.yugen.bundler.b2serve = true | .yugen.bundler.deadline_cut = true | .yugen.bundler.block_interval_ms = 75000 | .yugen.bundler.deliver_margin_ms = 60000 | .yugen.bundler.cap_flight_max = 4' "$T/n.json" > "$T/p.json"
yugen_check "$T/p.json" yb-fast || fail "planner flags refused"
o=$(yg_bundler_opts "$T/p.json")
[ "$o" = ', "--b2serve", "1", "--block-interval-ms", "75000", "--deliver-margin-ms", "60000", "--cap-flight-max", "4"' ] || fail "planner flags: $o"
jq '.yugen.bundler.b2serve = false | .yugen.bundler.deadline_cut = false' "$T/n.json" > "$T/p.json"
yugen_check "$T/p.json" yb-fast || fail "planner flags off refused"
o=$(yg_bundler_opts "$T/p.json")
[ "$o" = ', "--b2serve", "0", "--no-deadline-cut"' ] || fail "planner flags off: $o"
for bad in '.yugen.bundler.b2serve = "yes"' '.yugen.bundler.deadline_cut = 1' '.yugen.bundler.block_interval_ms = 999' '.yugen.bundler.deliver_margin_ms = -1' '.yugen.bundler.cap_flight_max = 65'; do
  jq "$bad" "$T/n.json" > "$T/p3.json"
  ! yugen_check "$T/p3.json" yb-fast 2>/dev/null || fail "accepted: $bad"
done
ok "planner and verifier flags: left out when unset, rendered when set, bounded"
