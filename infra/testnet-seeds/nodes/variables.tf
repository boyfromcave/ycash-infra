# Everything that is account- or operator-specific is a variable here; nothing in this directory
# names an account, a bucket, a person or a region.

variable "seeds" {
  description = "The seed host addresses, as the ips layer's `seeds` output: { seed-0 = { allocation_id, public_ip }, ... }. One instance per entry; every instance serves every enabled network."
  type = map(object({
    allocation_id = string
    public_ip     = string
  }))
  validation {
    condition     = length(var.seeds) >= 1 && alltrue([for k, s in var.seeds : can(regex("^[a-z0-9-]{1,32}$", k)) && can(regex("^eipalloc-[0-9a-f]+$", s.allocation_id)) && can(cidrhost("${s.public_ip}/32", 0))])
    error_message = "seeds: at least one entry; keys of lowercase letters, digits and dashes; allocation_id eipalloc-...; public_ip an IPv4 address."
  }
}

variable "availability_zones" {
  description = "Zones to spread the hosts over, round robin in key order (seed-0 in the first). Two or more is recommended."
  type        = list(string)
  validation {
    condition     = length(var.availability_zones) >= 1 && length(var.availability_zones) <= 6
    error_message = "availability_zones: 1 to 6 zones of the provider's region."
  }
}

variable "name_prefix" {
  description = "Prefix of every resource's Name tag and of the IAM role name. Keep it generic."
  type        = string
  default     = "testnet-seed"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,30}$", var.name_prefix))
    error_message = "name_prefix: lowercase letters, digits and dashes, starting with a letter, at most 31 characters."
  }
}

variable "tags" {
  description = "Extra tags on every resource. Keep them generic: no names, no account details."
  type        = map(string)
  default     = {}
}

variable "vpc_cidr" {
  description = "The hosts' own small VPC (one public subnet per zone, a /24 each, no NAT)."
  type        = string
  default     = "10.77.0.0/16"
  validation {
    condition     = can(cidrsubnet(var.vpc_cidr, 8, 0))
    error_message = "vpc_cidr must be an IPv4 CIDR of /16 to /20 (each zone gets a subnet 8 bits longer)."
  }
}

variable "image" {
  description = "The default ycashd image of every network, by digest: <repository>@sha256:<64 hex> (for example the node-image workflow's ghcr.io/<owner>/ycashd@sha256:...). One image serves every profile: the profile is a runtime argument. A network's own `image` overrides it. Changing it changes no AWS resource: seedctl rolls it out (README.md, \"Per-network lifecycle\")."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", var.image))
    error_message = "image must be pinned by digest: <repository>@sha256:<64 lowercase hex>."
  }
}

variable "networks" {
  description = <<-EOT
    The networks every host serves, one container each: { <key> = { profile, enabled, image,
    bootstrap, extra_args } }. The key names the network in seedctl, in the container name
    (ycashd-<key>) and in its data directory; the profile picks the ports, the magic and the node
    arguments (locals.tf, `profiles`): fast, slow and legacy are the three testnets
    (-testnet -testnetprofile=<profile>), main is mainnet (no -testnet; a separate stack, never
    beside a testnet). Adding or removing a network is one entry. `image` overrides var.image for
    that network; `bootstrap` (default true) imports var.prefix into an empty datadir (testnet
    profiles only); `extra_args` is appended after var.extra_args.

    `pool` (testnet profiles only; default none) runs a yolo stratum pool beside that network's node
    on every host (README.md, "The pool"): `image` the yolo image by digest (yolo-image.yml),
    `payout` a transparent address, always the node's -mineraddress (the node runs with
    -disablewallet -minetolocalwallet=0: no key on the host) and, unless `per_miner`, the address
    every block pays (yolo --payout), `port` the stratum port (default 3333, opened to
    var.pool_ingress_cidrs; yolo's status page is on port + 1, loopback only), `text` an optional
    coinbase text (yolo --text), `share_ratio` yolo's --share-ratio (default 1, the block target;
    above 1 needs a yolo with the flag). `per_miner` (default false) pays each miner at its stratum
    username instead (yolo without --payout; a transparent, Sapling or post-quantum address,
    optionally `<address>.<label>`; any other username is refused, there is no fallback address):
    it needs a yolo with paired jobs (yolo#16) and, for Sapling and post-quantum miners, a node with
    getcoinbasetemplatefor (6.22.0-beta3 or later). With it, `coinbase_concurrency` (default 2,
    1-64; yolo --coinbase-concurrency; above 2 the node also gets -rpcthreads of it plus 2, so do
    not set -rpcthreads in extra_args) and `max_paired_per_ip` (default 8, 1-4096; yolo
    --max-paired-per-ip). `min_block_interval` (default 0 = off, 0-300 seconds; yolo
    --min-block-interval, which yolo refuses on mainnet: needs a yolo with block pacing, yolo#19)
    holds a block the pool finds until that many seconds after its job's time, so a rented GPU on a
    testnet at minimum difficulty does not drive the difficulty up (README.md, "The pool"). The pool reaches the node only through its stock mining RPCs (and
    getcoinbasetemplatefor) on 127.0.0.1. `quote` (default null = off) runs the Yellowback quote agent
    beside the node (README.md, "The pool": "Pool quotes"): `image` the quote image by digest
    (quote-image.yml, from a ycash6 commit with the beta4 cadence), `poll_seconds` (default 75,
    the block time; 30-600) how often it fetches the price and calls yed_setquote; with it the node also gets
    -yellowbackpayoutaddress=<payout>, so `payout` must then be a P2PKH address (sm…, the tag's payout
    key; its key stays off the host), unless `payout_address` names the tag's payout key itself: a
    P2PKH address, or from beta4 (tag v2, rpcversion 11) a post-quantum one (tqf…/tqs…, 53 characters),
    which the node refuses as -mineraddress, so `payout` stays the transparent coinbase address. Until Yellowback is active on the network the node ignores the
    option and the agent waits (it logs once and asks again every poll).

    `insight` (default false) builds the node's transaction and address indexes (-txindex
    -insightexplorer -experimentalfeatures, the image's YCASHD_INSIGHT=1). Set it before the network's
    first import: turning it on later costs a reindex. `zmq` (default null = off) is a port: the node
    publishes hashblock and hashtx there (on 127.0.0.1, or on the explorer's internal network when the
    network has an explorer), from the end of the prefix import on.

    `explorer` (default none) runs a public block explorer beside that network's node (README.md,
    "The explorer"): Inzyght, PostgreSQL and a TLS proxy (Caddy), the same four-service shape as
    explorer/compose.yaml. It needs `insight = true`; `zmq` defaults to 28332 for it. `hostname` is the
    public name the proxy obtains a Let's Encrypt certificate for (its A record must point at the
    host's address; the optional certificate contact is var.explorer_acme_email); `tls` (default
    true; false = plain HTTP on port 80, for a test without a name). The Inzyght image is either `image` (a published image by digest; with `image_auth` = { parameter, user } a private ghcr.io image the host pulls with a token it reads from that SSM SecureString through its instance role, logged in for that pull only) or `build` = { repo,
    commit, jobs }: the host builds images/inzyght/Dockerfile itself (from this module's revision,
    delivered by the deploy workflow) against that repository at that full commit, and runs the
    locally built tag; this is the mode while Inzyght has no licence (no published image).
    `postgres_image` and `proxy_image` by digest. `threads`, `mem_limit_mb` and `log_level` (INFO, WARN
    or ERROR; DEBUG would log the database password) tune Inzyght; `pg_shared_buffers_mb` PostgreSQL;
    `node_mem_limit_mb` (default 2304, 512-65536) is the explorer's node container's memory limit, with
    2 GiB of swap allowed beyond it (README.md, "Host size"). `p2p_inbound` (default false) lets the
    explorer's node accept inbound P2P: its container publishes the network's P2P port (that port
    only, IPv4, on every host interface; RPC and ZMQ stay on the internal network), it advertises the
    host's address (-externalip, as every node here), and the security group opens that port to
    var.p2p_ingress_cidrs; the module refuses it with no p2p_ingress_cidrs or with a -listen in either
    extra_args. Without it the explorer's node publishes no port and the security group opens none
    for that network (README.md, "The explorer": "Inbound P2P"). `pools` (default none) adds the
    value-pools page under /pools/ (README.md, "The explorer": "Value pools"): our own small service
    (images/value-pools, `image` by digest, published by value-pools-image.yml) on the explorer's
    internal network, a second read-only RPC client of the node at its own fixed address;
    `mem_limit_mb` (default 128, 64-4096) its memory limit, `title` the network's name in the page's
    heading (letters, digits, spaces and ._()-, at most 60). Without it nothing is rendered for it and
    the network's config is what it was before the option.
    One explorer per host (it owns ports 80 and 443), never beside a pool.

    `lightwallet` (default none) runs a public light-wallet server beside that network's node
    (README.md, "The lightwallet"): lightwalletd-dd (`image`, by digest: lightwalletd-image.yml), a gRPC-web proxy (Envoy, `grpcweb_image`) and a TLS proxy (Caddy,
    `proxy_image`). It needs `insight = true` (lightwalletd's address calls read the node's address
    index). `hostname` is the public name the proxy obtains a Let's Encrypt certificate for (its A
    record must point at the host's address; the optional contact is var.lightwallet_acme_email);
    `tls` (default true; false = plain HTTP on port 80, with h2c for native gRPC, for a test without
    a name). Both protocols are served on that one name and port: native gRPC (the apps) and
    gRPC-web (the web wallet); every request goes through the gRPC-web proxy, whose filter
    translates gRPC-web and passes native gRPC through untouched. `grpcweb_origins` (required, no
    default) the CORS origins a browser page may call it from, each `http(s)://host[:port]`: the
    web wallet's real origins, named one by one; `*` is refused. `mem_limit_mb` (default 768) is lightwalletd's
    memory limit, `node_mem_limit_mb` (default 2304) the node container's, with 2 GiB of swap beyond
    it; `log_level` lightwalletd's (logrus 1-6, default 4 = info). The node's RPC is reachable from
    lightwalletd's fixed address on the host's internal network only; nothing but the proxy
    publishes a port. One lightwallet per host (it owns ports 80 and 443): never beside a pool or an
    explorer. `yellowback` (default: true on a testnet profile, false on main) runs lightwalletd with
    --yellowback (the Yellowback service, which needs the node's yed_* commands); main refuses true.
    On profile `main` (a mainnet light-wallet server) the node is mainnet's, with the same indexes.

    `snapshot` (default none) restores a published state bundle (bundles/state/FORMAT.md: one
    tarball, or its parts `<tarball>.000`, `.001`, ...) into an empty datadir before the node's first
    start, instead of the profile's prefix (a testnet network with a snapshot has no prefix):
    `base_url` the bundle's directory (https://.../, ending in /), `sums_sha256` the pinned sha256 of
    its SHA256SUMS, `tarball` the tarball's name (the whole stream's, for a bundle in parts), `height`
    the bundle's height (informational, shown by status). seedctl downloads SHA256SUMS and checks it
    against the pin, downloads the tarball or each part (resumable), checks each against SHA256SUMS,
    then extracts the stream into the datadir and deletes the downloads; nothing is extracted before
    every check passes. An existing datadir takes a snapshot only through `reset`; a network with
    `rpc_serve` keeps its wallet files across that reset (README, "Shared nodes"). A `full-insight` bundle needs `insight = true`
    (its block index records -txindex and -insightexplorer). The data volume must hold the tarball and
    the extracted datadir at once. A datadir that already holds a chain is left alone.

    `x402` (default none) runs the x402 demonstration beside that network's node (README.md, "The
    x402 host"; workspace docs/plans/x402-demonstrations.md §3.2): the paid chain-data API
    (`api_image`, x402-ycash examples/chain-api), the x402 facilitator (`facilitator_image`), the
    testnet faucet (`faucet_image`, images/faucet in testnet mode) and a TLS proxy (Caddy,
    `proxy_image`), all by digest. It needs `insight = true` (the API reads the address index) and
    a testnet profile. The node keeps its wallet: the faucet's, the only spending key on the host;
    the API's payTo is one of its transparent addresses, and the faucet sweeps what agents pay
    there back into its Sapling address. `hostname` is the public name the proxy obtains a Let's
    Encrypt certificate for over the TLS-ALPN challenge on 443 (the only port opened; the optional
    contact is var.x402_acme_email); `tls` false = plain HTTP on port 80, for a test without a name.
    Prices in zatoshis (decision D-10: `price_exact_zat` 10000 = 0.0001 YEC a paid request,
    `price_broadcast_zat` the paid broadcast route's, `zero_conf_cap_zat` 100000 = mempool
    settlement up to 0.001 YEC). `faucet`: a
    fixed `amount_zat` per payment, `daily_cap_zat` in any 24 h, `per_ip` and `per_address`
    payments per `window_seconds`, `pow_bits` of proof of work, `sweep_min_zat` (payTo balance that
    triggers a sweep). `paid_per_minute`, `unpaid_per_minute`, `free_per_minute`: the API's own
    requests a minute per client address; `conn_rate_limit` new TCP connections a minute per client
    address (the host's firewall). `explorer_url` and `lightwalletd` (host:port) the links the API's
    page shows. Memory limits, MiB: `node_mem_limit_mb` (default
    1536, with 2 GiB of swap beyond it), `api_mem_limit_mb`, `facilitator_mem_limit_mb`,
    `faucet_mem_limit_mb`. The node's RPC is reachable from the API's, the facilitator's and the
    faucet's fixed addresses on the host's internal network only; nothing but the proxy publishes a
    port. One x402 per host: never beside a pool, an explorer or a lightwallet.
    `shielded` (default none) adds the private routes (x402-ycash `sapling-proof`, /v1/private/…):
    the node's wallet issues a fresh diversified address of a Sapling address made for them on the
    host (NET/x402/zbase) per request, the API and the facilitator share the issued-address
    registry, and the facilitator signs receipts with a key made on the host (NET/x402/secrets/
    receipt-key; never in git or a GitHub secret). `price_zat` a private request's price,
    `confirmations` the policy each request carries (-1 = the mempool, up to the facilitator's
    maximum of 1), `max_outstanding` the issued requests held at once (each unpaid 402 issues one),
    `note_wait_ms` how long a settle waits for the client's note to reach the host's node.

    `attestors` (default none) runs Yellowback price attestor seats on that network (README.md, "The
    attestors"; workspace docs/plans/beta4/price-feed.md §2, item 3c): one yellowback-attest agent per
    seat (`image`, by digest: attest-image.yml). `seats` names the seats this host holds, each `seq`
    (the member's sequence number, yed_listattestors) and `memberkey` (its compressed public key, 66
    hex), both public; empty before the set's ceremony (the node runs, no agent). The keys themselves
    never pass through Terraform: they are generated on the host or delivered to it over an SSM
    session (seedctl attest-newkey, attest-import), and seedctl refuses a key that is not one of
    `seats`. One key on one host: a caller with several hosts checks that no seq or key is named
    twice (README.md, "The attestors": "One key, one host"). `backend` "node" (default) keeps the
    seat keys in this network's node wallet (the node keeps its wallet and the module opens no P2P
    port for it); "lightwalletd" (the light attestor, plan B-T3, not built yet) runs no node: the
    agents read the chain from the two `lightwalletd` endpoints (https://host[:port], two different
    servers) and seedctl refuses an image whose agent does not accept that backend. `every_blocks`
    (default 10) the signing cadence; `heartbeat_blocks` (default 576, half the fast testnet's
    livenessWindow; 0 = never) a SET_HEARTBEAT that keeps an idle seat from going DORMANT; `peers`
    the iroh endpoint ids (64 hex) of other attestors and subscribers to bootstrap the gossip swarm
    from (each agent prints its own; seedctl status shows none, the logs do); `relays` (default
    [] = iroh's defaults; ["none"] = direct only) the iroh relays; `cancel` (default true) the
    agents' cancel watcher; `subscribe` (default true, node backend only) a subscribe agent that
    feeds the topic into this host's node, so its pool holds every seat's statements (the
    monitoring view: seedctl status `attestors`); `mem_limit_mb` (default 128) each agent's memory
    limit. On a testnet profile only, never beside a pool, an explorer, a lightwallet or an x402.
    `yugen` (default none) makes the node a Yugen node and, optionally, runs a Yugen service beside it
    (README.md, "The Yugen hosts"). With a Yugen height (release 6.23 on testnet-yb-fast) ycashd
    needs System B's verifier and its verifying plan at startup (-yugenb2verify, -yugenbplan): the
    verifier `b2verify` is taken from `tools_image` (ycash-infra yugen-bundler-image.yml, by digest),
    the plan is fetched from `bplan.base_url` and checked against the pinned sha256 of its SHA256SUMS
    (`bplan.sums_sha256`), every file against that list; both reach the node read-only. `bundler`
    runs yugen-bundlerd (the bundling node, from the same `tools_image`) on the node's RPC: its
    JSON-RPC on 127.0.0.1:`port`, published by a TLS proxy (Caddy, `proxy_image`) at `hostname`
    (an A record for the host's address, Let's Encrypt over HTTP-01), basic auth required
    (var.yugen_bundler_auth). `activation_height` is the network's Yugen height (the release's; 0 is
    the placeholder, which no plan accepts); `max_bundle`, `sub_leaves`, `per_block` are its bundle
    shape (`max_bundle` at most 4,096, yugen-bundlerd's own default; it
    closes a bundle early when the next merge would not fit a block), `b2workers` its System B verifiers at once (each about 5-10 GB of memory; 0 = as memory
    allows), `b2timeout_s` a verification's deadline. `min_deliver_transfers` (default 1, at most
    `max_bundle`) is the fewest transfers a bundle is handed to the node with: above 1, a sub-bundle
    proven before its siblings is held for the merge. `predict_a_ms`, `predict_b_internal_ms` and
    `predict_b_top_ms` are the provers' expected proof times, which size the task leases (0 = the
    bundler's defaults, a fast card's: a slower prover's leases then expire before its proof arrives
    and no bundle is finished). `host` runs yugen-hostd (the Yugen mailbox /
    PIR host of lightwalletd-dd, `image`, by digest: yugen-hostd-image.yml) as host `id` (a pair in
    one root: `per_seed`, each seed key's own `hostname` and `id`), on the
    node's RPC, its JSON-RPC on 127.0.0.1:`port`, published by the TLS proxy at `hostname`; the
    host's queries.log holds method names only (debug logging is never enabled here); `operator` is
    the M-4 metadata it publishes (name, jurisdiction, contact; public). A host is one of a pair:
    run the second on another host (another root or another region), never beside the first. A
    `yugen` with a bundler or a host owns the host's HTTPS port: never beside an explorer, a
    lightwallet or an x402, and never both a bundler and a host on one network. (A plain `yugen`, the
    node alone, is not yet allowed beside a pool, an explorer, a lightwallet, an x402 or attestors:
    their renders do not mount the verifier; README.md, "The Yugen hosts", "Open".)
    `seeds` (default all) names the hosts of this root that run the network; the others leave it
    out (a host that applied it before stops it and keeps its data) and the fixed peers list only
    these. `rpc_serve` (default none) opens the node's RPC to other hosts on a private network
    (README.md, "Shared nodes"): ycashd binds it to the host's private address as well as loopback,
    admits only `cidrs` (peered VPCs: never a public range), and the security group opens the RPC
    port (and with `zmq`, the ZMQ port, whose publisher then binds the private address) to `cidrs`
    only; each client logs in with its own credential (var.rpc_serve_clients, rpcauth on the node).
    `node_remote` (default none) runs the network's services without a node of their own, on the
    node of another host (one that has `rpc_serve`): `host` (or, per host of this root, `per_seed`)
    is that node's private address, its RPC port the profile's, its ZMQ port `zmq_port` when set
    (the explorer's); a TCP relay (Envoy, `relay_image`, by digest) takes the node's place in the
    services' network, so they reach it at the address they always used, and the credential is
    var.node_remote_auth (or, per host, var.node_remote_auth_per_seed). No chain, no prefix and no P2P port on such a host.
  EOT
  type = map(object({
    profile    = string
    enabled    = optional(bool, true)
    image      = optional(string)
    bootstrap  = optional(bool, true)
    extra_args = optional(string, "")
    seeds      = optional(list(string))
    snapshot = optional(object({
      base_url    = string
      sums_sha256 = string
      tarball     = string
      height      = number
    }))
    rpc_serve = optional(object({
      cidrs = list(string)
      zmq   = optional(bool, false)
    }))
    node_remote = optional(object({
      host        = optional(string, "")
      per_seed    = optional(map(string), {})
      zmq_port    = optional(number)
      relay_image = string
    }))
    pool = optional(object({
      image       = string
      payout      = string
      port        = optional(number, 3333)
      text        = optional(string, "")
      share_ratio = optional(number, 1)
      # per-miner mode (yolo without --payout: each miner paid at its username)
      per_miner            = optional(bool, false)
      coinbase_concurrency = optional(number, 2)
      max_paired_per_ip    = optional(number, 8)
      # block pacing (yolo --min-block-interval; 0 = off, the flag not passed)
      min_block_interval = optional(number, 0)
      # pool quotes (yellowback-quote beside the node; null = off, nothing rendered)
      quote = optional(object({
        image          = string
        poll_seconds   = optional(number, 75)
        payout_address = optional(string)
      }))
    }))
    insight = optional(bool, false)
    zmq     = optional(number)
    explorer = optional(object({
      hostname = string
      tls      = optional(bool, true)
      image    = optional(string)
      build    = optional(object({ repo = string, commit = string, jobs = optional(number, 2) }))
      # a private ghcr.io image: the host reads a read:packages token from this SSM Parameter Store
      # SecureString (its instance role) at each pull, logs in for that pull only and logs out
      image_auth     = optional(object({ parameter = string, user = string }))
      postgres_image = string
      proxy_image    = string
      threads        = optional(number, 4)
      mem_limit_mb   = optional(number, 768)
      log_level      = optional(string, "INFO")
      # PostgreSQL's shared_buffers, MiB (Inzyght's pg_tune.sh value for a small host)
      pg_shared_buffers_mb = optional(number, 256)
      # the node container's memory limit, MiB (its swap allowance is 2048 MiB beyond it)
      node_mem_limit_mb = optional(number, 2304)
      # accept inbound P2P: publish the network's P2P port, open it to var.p2p_ingress_cidrs
      p2p_inbound = optional(bool, false)
      # the value-pools page under /pools/ (images/value-pools), our own sidecar beside Inzyght
      pools = optional(object({
        image        = string
        mem_limit_mb = optional(number, 128)
        title        = optional(string, "")
      }))
    }))
    lightwallet = optional(object({
      hostname      = string
      tls           = optional(bool, true)
      image         = string
      grpcweb_image = string
      proxy_image   = string
      # the web wallet's origins (CORS), each http(s)://host[:port]; required, never "*"
      grpcweb_origins = list(string)
      # lightwalletd's memory limit, MiB
      mem_limit_mb = optional(number, 768)
      # the node container's memory limit, MiB (its swap allowance is 2048 MiB beyond it)
      node_mem_limit_mb = optional(number, 2304)
      # lightwalletd's --log-level (logrus: 4 = info)
      log_level = optional(number, 4)
      # lightwalletd's --yellowback; null = true on a testnet profile, false on main
      yellowback = optional(bool)
    }))
    x402 = optional(object({
      hostname          = string
      tls               = optional(bool, true)
      api_image         = string
      facilitator_image = string
      faucet_image      = string
      proxy_image       = string
      explorer_url      = optional(string, "")
      lightwalletd      = optional(string, "") # the light-wallet server agents pay through, host:port
      # prices and settlement, zatoshis (D-10)
      price_exact_zat     = optional(number, 10000)
      price_broadcast_zat = optional(number, 10000)
      zero_conf_cap_zat   = optional(number, 100000)
      # per client address: the API's requests a minute (paid, unpaid, free routes); new connections
      # a minute (the host's firewall)
      paid_per_minute   = optional(number, 120)
      unpaid_per_minute = optional(number, 30)
      free_per_minute   = optional(number, 120)
      conn_rate_limit   = optional(number, 60)
      faucet = optional(object({
        amount_zat     = optional(number, 10000000)   # 0.1 testnet YEC a payment
        daily_cap_zat  = optional(number, 1000000000) # 10 testnet YEC in any 24 h
        per_ip         = optional(number, 1)
        per_address    = optional(number, 1)
        window_seconds = optional(number, 86400)
        pow_bits       = optional(number, 16)
        sweep_min_zat  = optional(number, 1000000) # sweep payTo into the faucet once it holds 0.01
      }), {})
      node_mem_limit_mb        = optional(number, 1536)
      api_mem_limit_mb         = optional(number, 256)
      facilitator_mem_limit_mb = optional(number, 192)
      faucet_mem_limit_mb      = optional(number, 96)
      # the private routes (sapling-proof); null = transparent routes only
      shielded = optional(object({
        price_zat       = optional(number, 10000) # 0.0001 testnet YEC a private request
        confirmations   = optional(number, -1)    # the mempool, as the transparent routes
        max_outstanding = optional(number, 1000)
        note_wait_ms    = optional(number, 30000)
      }))
    }))
    # A wallet node that sends Yugen through a bundler first (ycashd -yugenbundler, beta6): the
    # bundlers' open wallet routes (https://<bundler>/wallet: yugen.bundler.wallet, no credential);
    # seedctl writes the lines into ycash.conf. wait_blocks is -yugenbundlerwait (the wallet's leaf fallback after that many
    # blocks). Only on a node with a wallet.
    yugen_client = optional(object({
      bundlers    = list(string)
      wait_blocks = optional(number, 8)
    }))
    yugen = optional(object({
      tools_image = string
      bplan = object({
        base_url    = string
        sums_sha256 = string
      })
      proxy_image = optional(string, "")
      bundler = optional(object({
        hostname          = string
        activation_height = number
        port              = optional(number, 18240)
        max_bundle        = optional(number, 4)
        sub_leaves        = optional(number, 4)
        per_block         = optional(number, 4)
        b2workers         = optional(number, 0)
        b2timeout_s       = optional(number, 600)
        mem_limit_mb      = optional(number, 24576)
        # Delivery and lease sizing (0 = yugen-bundlerd's own default, the flag is left out).
        min_deliver_transfers = optional(number, 1)
        predict_a_ms          = optional(number, 0)
        predict_b_internal_ms = optional(number, 0)
        predict_b_top_ms      = optional(number, 0)
        # Batch submission (submittransfers, yugen-bundler ce606e7 or later; docs/batch-submit.md):
        # 0 = yugen-bundlerd's own default (4 checks, 60 s, 4 calls, 128 items, 32 MiB), flag left out.
        # batch_body_max at most 64000000, the proxy's request-body cap (Caddy max_size 64MB = 64,000,000 bytes).
        batch_checks          = optional(number, 0)
        batch_check_timeout_s = optional(number, 0)
        batch_inflight        = optional(number, 0)
        batch_max             = optional(number, 0)
        batch_body_max        = optional(number, 0)
        # Admit first, verify behind (yugen-bundler docs/admit-first.md; needs a node with
        # yugen_checktransfer's cheap/proofs modes, ycash6 #214): the credentialed listener answers
        # after the node's cheap checks, proof_checks background workers verify the proofs
        # (0 = yugen-bundlerd's own default, 2). false: the synchronous check, as before.
        admit_first  = optional(bool, false)
        proof_checks = optional(number, 0)
        # The planner and the verifier (yugen-bundler docs/planner-deadline.md and
        # docs/persistent-verifier.md; yugen-bundlerd with --b2serve and --deadline-cut): null or 0 =
        # yugen-bundlerd's own default, the flag left out. b2serve: persistent `b2verify serve`
        # workers (about 10 GB each for their whole life: size b2workers and mem_limit_mb for it);
        # false: one b2verify process a check. deadline_cut false: --no-deadline-cut.
        b2serve           = optional(bool)
        deadline_cut      = optional(bool)
        block_interval_ms = optional(number, 0)
        deliver_margin_ms = optional(number, 0)
        cap_flight_max    = optional(number, 0)
        # The open wallet route (yugen-bundler docs/open-wallet-route.md): submittransfer and
        # gettransferstatus without a credential at https://<hostname>/wallet, on its own loopback
        # port; per client a token bucket (rate_per_s, burst; a submission costs submit_cost tokens),
        # `pending` transfers at once, `inflight` requests in all; at the proxy, new connections to
        # 443 above conn_rate_limit a minute per address are dropped. null: no open route.
        wallet = optional(object({
          port            = optional(number, 18241)
          rate_per_s      = optional(number, 2)
          burst           = optional(number, 30)
          submit_cost     = optional(number, 10)
          pending         = optional(number, 4)
          inflight        = optional(number, 16)
          conn_rate_limit = optional(number, 120)
        }))
      }))
      host = optional(object({
        image = string
        # one host per seed key of this root, each its own public name and host id (a pair of hosts
        # in one root: seed-0 = H0, seed-1 = H1); `hostname` and `id` instead for a root of one host
        per_seed = optional(map(object({
          hostname = string
          id       = string
        })), {})
        hostname     = optional(string, "")
        id           = optional(string, "")
        port         = optional(number, 19501)
        mem_limit_mb = optional(number, 1024)
        operator = optional(object({
          name         = string
          jurisdiction = optional(string, "")
          contact      = optional(string, "")
        }))
      }))
    }))
    attestors = optional(object({
      image            = string
      backend          = optional(string, "node")
      lightwalletd     = optional(list(string), [])
      seats            = optional(list(object({ seq = number, memberkey = string })), [])
      every_blocks     = optional(number, 10)
      heartbeat_blocks = optional(number, 576)
      peers            = optional(list(string), [])
      relays           = optional(list(string), [])
      cancel           = optional(bool, true)
      subscribe        = optional(bool, true)
      mem_limit_mb     = optional(number, 128)
    }))
  }))
  default = {
    yb-fast = { profile = "fast" }
    yb-slow = { profile = "slow" }
    legacy  = { profile = "legacy" }
    main    = { profile = "main", enabled = false }
  }
  validation {
    condition     = alltrue([for k, n in var.networks : can(regex("^[a-z][a-z0-9-]{0,15}$", k)) && contains(["fast", "slow", "legacy", "main"], n.profile)])
    error_message = "networks: keys of lowercase letters, digits and dashes (at most 16, starting with a letter); profile one of fast, slow, legacy, main."
  }
  validation {
    condition     = alltrue([for k, n in var.networks : n.image == null || can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", coalesce(n.image, "-")))])
    error_message = "networks: every image override must be pinned by digest."
  }
  validation {
    condition     = alltrue([for k, n in var.networks : can(regex("^[A-Za-z0-9=:._,/ +-]*$", n.extra_args))])
    error_message = "networks: extra_args: letters, digits, spaces and = : . _ , / + - only."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.pool == null ? true : (
      n.profile != "main" &&
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.pool.image)) &&
      can(regex("^[1-9A-HJ-NP-Za-km-z]{26,40}$", n.pool.payout)) &&
      n.pool.port >= 1024 && n.pool.port <= 65534 && floor(n.pool.port) == n.pool.port &&
      !contains([18832, 18833, 18932, 18933, 19032, 19033, 8832, 8833], n.pool.port) &&
      !contains([18832, 18833, 18932, 18933, 19032, 19033, 8832, 8833], n.pool.port + 1) &&
      can(regex("^[A-Za-z0-9 ._:/-]{0,60}$", n.pool.text)) &&
      n.pool.share_ratio >= 1 && n.pool.share_ratio <= 1000000 && floor(n.pool.share_ratio) == n.pool.share_ratio &&
      n.pool.coinbase_concurrency >= 1 && n.pool.coinbase_concurrency <= 64 && floor(n.pool.coinbase_concurrency) == n.pool.coinbase_concurrency &&
      n.pool.max_paired_per_ip >= 1 && n.pool.max_paired_per_ip <= 4096 && floor(n.pool.max_paired_per_ip) == n.pool.max_paired_per_ip &&
      n.pool.min_block_interval >= 0 && n.pool.min_block_interval <= 300 && floor(n.pool.min_block_interval) == n.pool.min_block_interval
    )])
    error_message = "networks: pool on a testnet profile only, image pinned by digest, payout a base58 transparent address, port 1024-65534 clear of every node port (port + 1 is the status page), text of at most 60 letters, digits, spaces and . _ : / -, share_ratio a whole number from 1 to 1000000, coinbase_concurrency a whole number from 1 to 64, max_paired_per_ip a whole number from 1 to 4096, min_block_interval a whole number of seconds from 0 to 300."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.pool == null ? true : n.pool.quote == null ? true : (
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.pool.quote.image)) &&
      (n.pool.quote.payout_address == null ? can(regex("^sm[1-9A-HJ-NP-Za-km-z]{33}$", n.pool.payout)) :
      can(regex("^(sm[1-9A-HJ-NP-Za-km-z]{33}|tq[fs][1-9A-HJ-NP-Za-km-z]{50})$", n.pool.quote.payout_address))) &&
      n.pool.quote.poll_seconds >= 30 && n.pool.quote.poll_seconds <= 600 && floor(n.pool.quote.poll_seconds) == n.pool.quote.poll_seconds &&
      !can(regex("(^| )-yellowbackpayout", n.extra_args))
    )])
    error_message = "networks: a pool's quote needs its image pinned by digest, a P2PKH payout (sm..., 35 characters: the coinbase tag's payout key) or a payout_address that is P2PKH or post-quantum (tqf.../tqs..., 53 characters: tag v2), poll_seconds a whole number from 30 to 600, and no -yellowbackpayout* in extra_args (the module sets -yellowbackpayoutaddress)."
  }
  validation {
    # yolo needs the node's -rpcthreads at least coinbase_concurrency + 2; above 2 the module sets it
    condition = alltrue([for k, n in var.networks : n.pool == null ? true : (
      !n.pool.per_miner || n.pool.coinbase_concurrency <= 2 || !can(regex("(^| )-rpcthreads=", n.extra_args))
    )])
    error_message = "networks: a per-miner pool with coinbase_concurrency above 2 sets the node's -rpcthreads itself; remove -rpcthreads from extra_args."
  }
  validation {
    condition     = length(distinct([for k, n in var.networks : n.pool.port if n.enabled && n.pool != null])) == length([for k, n in var.networks : k if n.enabled && n.pool != null])
    error_message = "networks: two pools share a stratum port."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.zmq == null ? true : (
      n.zmq >= 1024 && n.zmq <= 65535 && floor(n.zmq) == n.zmq &&
      !contains([18832, 18833, 18932, 18933, 19032, 19033, 8832, 8833], n.zmq)
    )])
    error_message = "networks: zmq is a port from 1024 to 65535 clear of every node port (null = off)."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.explorer == null ? true : (
      n.insight && n.pool == null &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", n.explorer.hostname)) &&
      (n.explorer.image == null) != (n.explorer.build == null) &&
      (n.explorer.image == null || can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", coalesce(n.explorer.image, "-")))) &&
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.explorer.postgres_image)) &&
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.explorer.proxy_image)) &&
      contains(["INFO", "WARN", "ERROR"], n.explorer.log_level) &&
      n.explorer.threads >= 1 && n.explorer.threads <= 64 && floor(n.explorer.threads) == n.explorer.threads &&
      n.explorer.mem_limit_mb >= 256 && n.explorer.mem_limit_mb <= 65536 && floor(n.explorer.mem_limit_mb) == n.explorer.mem_limit_mb &&
      n.explorer.pg_shared_buffers_mb >= 32 && n.explorer.pg_shared_buffers_mb <= 16384 && floor(n.explorer.pg_shared_buffers_mb) == n.explorer.pg_shared_buffers_mb &&
      n.explorer.node_mem_limit_mb >= 512 && n.explorer.node_mem_limit_mb <= 65536 && floor(n.explorer.node_mem_limit_mb) == n.explorer.node_mem_limit_mb &&
      (n.explorer.pools == null ? true : (
        can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.explorer.pools.image)) &&
        n.explorer.pools.mem_limit_mb >= 64 && n.explorer.pools.mem_limit_mb <= 4096 && floor(n.explorer.pools.mem_limit_mb) == n.explorer.pools.mem_limit_mb &&
        can(regex("^[A-Za-z0-9 ._()-]{0,60}$", n.explorer.pools.title))
      ))
    )])
    error_message = "networks: an explorer needs insight = true and no pool; hostname a lowercase DNS name; exactly one of image (by digest) and build; postgres_image and proxy_image by digest; log_level INFO, WARN or ERROR; threads 1-64, mem_limit_mb 256-65536, pg_shared_buffers_mb 32-16384, node_mem_limit_mb 512-65536, whole numbers; pools (optional): image by digest, mem_limit_mb 64-4096, title letters, digits, spaces and ._()- (at most 60)."
  }
  validation {
    condition = alltrue([for k, n in var.networks : try(n.explorer.build, null) == null ? true : (
      can(regex("^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", n.explorer.build.repo)) &&
      can(regex("^[0-9a-f]{40}$", n.explorer.build.commit)) &&
      n.explorer.build.jobs >= 1 && n.explorer.build.jobs <= 16 && floor(n.explorer.build.jobs) == n.explorer.build.jobs
    )])
    error_message = "networks: explorer.build: repo https://github.com/<owner>/<repo>, commit a full 40-hex SHA, jobs a whole number from 1 to 16."
  }
  validation {
    condition = alltrue([for k, n in var.networks : try(n.explorer.image_auth, null) == null ? true : (
      n.explorer.image != null && startswith(coalesce(n.explorer.image, "-"), "ghcr.io/") &&
      can(regex("^(/[A-Za-z0-9_.-]+){1,8}$", n.explorer.image_auth.parameter)) &&
      can(regex("^[A-Za-z0-9-]{1,39}$", n.explorer.image_auth.user))
    )])
    error_message = "networks: explorer.image_auth needs explorer.image on ghcr.io; parameter an SSM parameter name /a/b (at most 8 levels of A-Z a-z 0-9 _ . -), user a GitHub user name."
  }
  validation {
    condition     = length([for k, n in var.networks : k if n.enabled && n.explorer != null]) <= 1
    error_message = "networks: one explorer per host (it owns ports 80 and 443)."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.lightwallet == null ? true : (
      n.insight && n.pool == null && n.explorer == null && (n.profile != "main" || n.lightwallet.yellowback != true) &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", n.lightwallet.hostname)) &&
      alltrue([for i in [n.lightwallet.image, n.lightwallet.grpcweb_image, n.lightwallet.proxy_image] :
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", i))]) &&
      length(n.lightwallet.grpcweb_origins) >= 1 &&
      alltrue([for o in n.lightwallet.grpcweb_origins : can(regex("^https?://[a-z0-9.-]+(:[0-9]{1,5})?$", o))]) &&
      n.lightwallet.mem_limit_mb >= 256 && n.lightwallet.mem_limit_mb <= 65536 && floor(n.lightwallet.mem_limit_mb) == n.lightwallet.mem_limit_mb &&
      n.lightwallet.node_mem_limit_mb >= 512 && n.lightwallet.node_mem_limit_mb <= 65536 && floor(n.lightwallet.node_mem_limit_mb) == n.lightwallet.node_mem_limit_mb &&
      n.lightwallet.log_level >= 1 && n.lightwallet.log_level <= 6 && floor(n.lightwallet.log_level) == n.lightwallet.log_level
    )])
    error_message = "networks: a lightwallet needs insight = true, no pool and no explorer (and on main, yellowback not true); hostname a lowercase DNS name; image, grpcweb_image and proxy_image pinned by digest; grpcweb_origins one or more http(s)://host[:port], never \"*\"; mem_limit_mb 256-65536, node_mem_limit_mb 512-65536, log_level 1-6, whole numbers."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.x402 == null ? true : (
      n.insight && n.pool == null && n.explorer == null && n.lightwallet == null && n.profile != "main" &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", n.x402.hostname)) &&
      alltrue([for i in [n.x402.api_image, n.x402.facilitator_image, n.x402.faucet_image, n.x402.proxy_image] :
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", i))]) &&
      can(regex("^(https://[a-z0-9.-]+(/[A-Za-z0-9._~/-]*)?)?$", n.x402.explorer_url)) &&
      can(regex("^([a-z0-9.-]{1,253}(:[0-9]{1,5})?)?$", n.x402.lightwalletd)) &&
      alltrue([for v in [n.x402.price_exact_zat, n.x402.price_broadcast_zat] : v >= 1 && v <= 100000000 && floor(v) == v]) &&
      n.x402.zero_conf_cap_zat >= 1 && n.x402.zero_conf_cap_zat <= 100000000 && floor(n.x402.zero_conf_cap_zat) == n.x402.zero_conf_cap_zat &&
      alltrue([for v in [n.x402.paid_per_minute, n.x402.unpaid_per_minute, n.x402.free_per_minute, n.x402.conn_rate_limit] : v >= 1 && v <= 100000 && floor(v) == v]) &&
      n.x402.faucet.amount_zat >= 1 && n.x402.faucet.amount_zat <= 10000000000 && floor(n.x402.faucet.amount_zat) == n.x402.faucet.amount_zat &&
      n.x402.faucet.daily_cap_zat >= n.x402.faucet.amount_zat && n.x402.faucet.daily_cap_zat <= 1000000000000 && floor(n.x402.faucet.daily_cap_zat) == n.x402.faucet.daily_cap_zat &&
      alltrue([for v in [n.x402.faucet.per_ip, n.x402.faucet.per_address] : v >= 1 && v <= 1000 && floor(v) == v]) &&
      n.x402.faucet.window_seconds >= 60 && n.x402.faucet.window_seconds <= 2592000 && floor(n.x402.faucet.window_seconds) == n.x402.faucet.window_seconds &&
      n.x402.faucet.pow_bits >= 0 && n.x402.faucet.pow_bits <= 28 && floor(n.x402.faucet.pow_bits) == n.x402.faucet.pow_bits &&
      n.x402.faucet.sweep_min_zat >= 1 && n.x402.faucet.sweep_min_zat <= 10000000000 && floor(n.x402.faucet.sweep_min_zat) == n.x402.faucet.sweep_min_zat &&
      n.x402.node_mem_limit_mb >= 512 && n.x402.node_mem_limit_mb <= 65536 && floor(n.x402.node_mem_limit_mb) == n.x402.node_mem_limit_mb &&
      n.x402.api_mem_limit_mb >= 64 && n.x402.api_mem_limit_mb <= 8192 && floor(n.x402.api_mem_limit_mb) == n.x402.api_mem_limit_mb &&
      n.x402.facilitator_mem_limit_mb >= 64 && n.x402.facilitator_mem_limit_mb <= 8192 && floor(n.x402.facilitator_mem_limit_mb) == n.x402.facilitator_mem_limit_mb &&
      n.x402.faucet_mem_limit_mb >= 32 && n.x402.faucet_mem_limit_mb <= 4096 && floor(n.x402.faucet_mem_limit_mb) == n.x402.faucet_mem_limit_mb
    )])
    error_message = "networks: an x402 needs insight = true, a testnet profile, no pool, explorer or lightwallet; hostname a lowercase DNS name; api_image, facilitator_image, faucet_image and proxy_image pinned by digest; explorer_url empty or https://host[/path]; lightwalletd empty or host[:port]; prices and zero_conf_cap_zat 1-100000000 zat; rate limits 1-100000; faucet: amount_zat 1-10000000000, daily_cap_zat at least amount_zat, per_ip and per_address 1-1000, window_seconds 60-2592000, pow_bits 0-28, sweep_min_zat 1-10000000000; node_mem_limit_mb 512-65536, api and facilitator 64-8192, faucet 32-4096; whole numbers."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.x402 == null ? true : n.x402.shielded == null ? true : (
      n.x402.shielded.price_zat >= 1 && n.x402.shielded.price_zat <= 100000000 && floor(n.x402.shielded.price_zat) == n.x402.shielded.price_zat &&
      n.x402.shielded.confirmations >= -1 && n.x402.shielded.confirmations <= 1 && floor(n.x402.shielded.confirmations) == n.x402.shielded.confirmations &&
      n.x402.shielded.max_outstanding >= 1 && n.x402.shielded.max_outstanding <= 100000 && floor(n.x402.shielded.max_outstanding) == n.x402.shielded.max_outstanding &&
      n.x402.shielded.note_wait_ms >= 0 && n.x402.shielded.note_wait_ms <= 60000 && floor(n.x402.shielded.note_wait_ms) == n.x402.shielded.note_wait_ms
    )])
    error_message = "networks: an x402's shielded: price_zat 1-100000000, confirmations -1 to 1 (the facilitator settles up to one block deep), max_outstanding 1-100000, note_wait_ms 0-60000; whole numbers."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.attestors == null ? true : (
      n.profile != "main" && n.pool == null && n.explorer == null && n.lightwallet == null && n.x402 == null &&
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.attestors.image)) &&
      contains(["node", "lightwalletd"], n.attestors.backend) &&
      length(n.attestors.seats) <= 15 &&
      alltrue([for s in n.attestors.seats : s.seq >= 0 && s.seq <= 65535 && floor(s.seq) == s.seq && can(regex("^0[23][0-9a-f]{64}$", s.memberkey))]) &&
      length(distinct([for s in n.attestors.seats : s.seq])) == length(n.attestors.seats) &&
      length(distinct([for s in n.attestors.seats : s.memberkey])) == length(n.attestors.seats) &&
      (n.attestors.backend == "lightwalletd" ?
        length(n.attestors.lightwalletd) == 2 && length(distinct(n.attestors.lightwalletd)) == 2 &&
        alltrue([for e in n.attestors.lightwalletd : can(regex("^https://[a-z0-9.-]+(:[0-9]{1,5})?$", e))])
      : length(n.attestors.lightwalletd) == 0) &&
      n.attestors.every_blocks >= 1 && n.attestors.every_blocks <= 1000 && floor(n.attestors.every_blocks) == n.attestors.every_blocks &&
      n.attestors.heartbeat_blocks >= 0 && n.attestors.heartbeat_blocks <= 100000 && floor(n.attestors.heartbeat_blocks) == n.attestors.heartbeat_blocks &&
      alltrue([for p in n.attestors.peers : can(regex("^[0-9a-f]{64}$", p))]) &&
      alltrue([for r in n.attestors.relays : can(regex("^(none|https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?)$", r))]) &&
      n.attestors.mem_limit_mb >= 64 && n.attestors.mem_limit_mb <= 4096 && floor(n.attestors.mem_limit_mb) == n.attestors.mem_limit_mb &&
      !can(regex("(^| )-disablewallet", n.extra_args))
    )])
    error_message = "networks: attestors on a testnet profile only, never beside a pool, an explorer, a lightwallet or an x402; image pinned by digest; backend node or lightwalletd; seats: at most 15, each seq a whole number 0-65535 and memberkey a compressed public key (66 hex), no seq or key twice; lightwalletd: exactly two different https://host[:port] endpoints with backend lightwalletd, none otherwise; every_blocks 1-1000, heartbeat_blocks 0-100000, mem_limit_mb 64-4096, whole numbers; peers 64-hex endpoint ids; relays none or https URLs; no -disablewallet in extra_args (the node wallet holds the seat keys)."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.yugen == null ? true : (
      n.profile != "main" && n.pool == null && n.attestors == null && n.explorer == null && n.lightwallet == null && n.x402 == null &&
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.yugen.tools_image)) &&
      can(regex("^https://[A-Za-z0-9._~/%-]+/$", n.yugen.bplan.base_url)) &&
      can(regex("^[0-9a-f]{64}$", n.yugen.bplan.sums_sha256)) &&
      !(n.yugen.bundler != null && n.yugen.host != null) &&
      ((n.yugen.bundler == null && n.yugen.host == null) || can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.yugen.proxy_image)))
    )])
    error_message = "networks: a yugen on a testnet profile only, never beside a pool, attestors, an explorer, a lightwallet or an x402 (their nodes do not mount the verifier yet); tools_image pinned by digest; bplan.base_url https://.../ (ending in /), bplan.sums_sha256 64 lowercase hex; a bundler or a host (never both) needs proxy_image pinned by digest and no explorer, lightwallet or x402 on the network."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.yugen_client == null ? true : (
      length(n.yugen_client.bundlers) >= 1 && length(n.yugen_client.bundlers) <= 4 &&
      alltrue([for u in n.yugen_client.bundlers : can(regex("^https://[a-z0-9.-]+(:[0-9]{1,5})?(/wallet)?/?$", u))]) &&
      n.yugen_client.wait_blocks >= 1 && n.yugen_client.wait_blocks <= 1000 && floor(n.yugen_client.wait_blocks) == n.yugen_client.wait_blocks &&
      n.pool == null && n.explorer == null && n.lightwallet == null && try(n.yugen.host, null) == null &&
      (try(n.yugen.bundler, null) == null || n.rpc_serve != null) && !strcontains(n.extra_args, "-disablewallet")
    )])
    error_message = "networks: yugen_client: 1-4 bundler URLs https://host[:port][/wallet] without credentials; wait_blocks 1-1000, whole; only on a node with a wallet (no pool, explorer, lightwallet, Yugen host, wallet-less bundler node or -disablewallet)."
  }

  validation {
    condition = alltrue([for k, n in var.networks : try(n.yugen.bundler, null) == null ? true : (
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", n.yugen.bundler.hostname)) &&
      n.yugen.bundler.activation_height >= 0 && floor(n.yugen.bundler.activation_height) == n.yugen.bundler.activation_height &&
      n.yugen.bundler.port >= 1024 && n.yugen.bundler.port <= 65535 && floor(n.yugen.bundler.port) == n.yugen.bundler.port &&
      n.yugen.bundler.max_bundle >= 1 && n.yugen.bundler.max_bundle <= 4096 && floor(n.yugen.bundler.max_bundle) == n.yugen.bundler.max_bundle &&
      alltrue([for v in [n.yugen.bundler.sub_leaves, n.yugen.bundler.per_block] : v >= 1 && v <= 64 && floor(v) == v]) &&
      n.yugen.bundler.b2workers >= 0 && n.yugen.bundler.b2workers <= 64 && floor(n.yugen.bundler.b2workers) == n.yugen.bundler.b2workers &&
      n.yugen.bundler.b2timeout_s >= 30 && n.yugen.bundler.b2timeout_s <= 3600 && floor(n.yugen.bundler.b2timeout_s) == n.yugen.bundler.b2timeout_s &&
      n.yugen.bundler.mem_limit_mb >= 2048 && n.yugen.bundler.mem_limit_mb <= 524288 && floor(n.yugen.bundler.mem_limit_mb) == n.yugen.bundler.mem_limit_mb &&
      n.yugen.bundler.min_deliver_transfers >= 1 && n.yugen.bundler.min_deliver_transfers <= n.yugen.bundler.max_bundle && floor(n.yugen.bundler.min_deliver_transfers) == n.yugen.bundler.min_deliver_transfers &&
      alltrue([for v in [n.yugen.bundler.predict_a_ms, n.yugen.bundler.predict_b_internal_ms, n.yugen.bundler.predict_b_top_ms] : v >= 0 && v <= 3600000 && floor(v) == v]) &&
      alltrue([for v in [n.yugen.bundler.batch_checks, n.yugen.bundler.batch_inflight] : v >= 0 && v <= 16 && floor(v) == v]) &&
      n.yugen.bundler.batch_check_timeout_s >= 0 && n.yugen.bundler.batch_check_timeout_s <= 600 && floor(n.yugen.bundler.batch_check_timeout_s) == n.yugen.bundler.batch_check_timeout_s &&
      n.yugen.bundler.batch_max >= 0 && n.yugen.bundler.batch_max <= 128 && floor(n.yugen.bundler.batch_max) == n.yugen.bundler.batch_max &&
      n.yugen.bundler.batch_body_max >= 0 && n.yugen.bundler.batch_body_max <= 64000000 && floor(n.yugen.bundler.batch_body_max) == n.yugen.bundler.batch_body_max &&
      n.yugen.bundler.proof_checks >= 0 && n.yugen.bundler.proof_checks <= 16 && floor(n.yugen.bundler.proof_checks) == n.yugen.bundler.proof_checks &&
      (n.yugen.bundler.block_interval_ms == 0 || (n.yugen.bundler.block_interval_ms >= 1000 && n.yugen.bundler.block_interval_ms <= 3600000)) && floor(n.yugen.bundler.block_interval_ms) == n.yugen.bundler.block_interval_ms &&
      n.yugen.bundler.deliver_margin_ms >= 0 && n.yugen.bundler.deliver_margin_ms <= 3600000 && floor(n.yugen.bundler.deliver_margin_ms) == n.yugen.bundler.deliver_margin_ms &&
      n.yugen.bundler.cap_flight_max >= 0 && n.yugen.bundler.cap_flight_max <= 64 && floor(n.yugen.bundler.cap_flight_max) == n.yugen.bundler.cap_flight_max &&
      (n.yugen.bundler.wallet == null ? true : (
        n.yugen.bundler.wallet.port >= 1024 && n.yugen.bundler.wallet.port <= 65535 && floor(n.yugen.bundler.wallet.port) == n.yugen.bundler.wallet.port && n.yugen.bundler.wallet.port != n.yugen.bundler.port &&
        n.yugen.bundler.wallet.rate_per_s > 0 && n.yugen.bundler.wallet.rate_per_s <= 100 &&
        alltrue([for v in [n.yugen.bundler.wallet.burst, n.yugen.bundler.wallet.submit_cost] : v >= 1 && v <= 1000 && floor(v) == v]) && n.yugen.bundler.wallet.submit_cost <= n.yugen.bundler.wallet.burst &&
        alltrue([for v in [n.yugen.bundler.wallet.pending, n.yugen.bundler.wallet.inflight] : v >= 1 && v <= 256 && floor(v) == v]) &&
        n.yugen.bundler.wallet.conn_rate_limit >= 1 && n.yugen.bundler.wallet.conn_rate_limit <= 10000 && floor(n.yugen.bundler.wallet.conn_rate_limit) == n.yugen.bundler.wallet.conn_rate_limit
      ))
    )])
    error_message = "networks: a yugen bundler: hostname a lowercase DNS name; activation_height the network's Yugen height (0 = the placeholder, refused at plan); port 1024-65535; max_bundle 1-4096; sub_leaves, per_block 1-64; min_deliver_transfers 1 to max_bundle; predict_*_ms 0-3600000; b2workers 0-64; b2timeout_s 30-3600; mem_limit_mb 2048-524288; wallet: port 1024-65535 and not the bundler's port, rate_per_s above 0 to 100, burst and submit_cost 1-1000 (submit_cost at most burst), pending and inflight 1-256, conn_rate_limit 1-10000; batch_body_max 0-64000000 (the proxy cap); whole numbers."
  }
  validation {
    condition = alltrue([for k, n in var.networks : try(n.yugen.host, null) == null ? true : (
      alltrue([for h in concat(values(n.yugen.host.per_seed), n.yugen.host.hostname == "" && n.yugen.host.id == "" ? [] : [{ hostname = n.yugen.host.hostname, id = n.yugen.host.id }]) :
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", h.hostname)) && can(regex("^[A-Za-z0-9]{1,8}$", h.id))]) &&
      (length(n.yugen.host.per_seed) > 0) != (n.yugen.host.hostname != "") &&
      length(distinct([for h in values(n.yugen.host.per_seed) : h.id])) == length(n.yugen.host.per_seed) &&
      length(distinct([for h in values(n.yugen.host.per_seed) : h.hostname])) == length(n.yugen.host.per_seed) &&
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.yugen.host.image)) &&
      n.yugen.host.port >= 1024 && n.yugen.host.port <= 65535 && floor(n.yugen.host.port) == n.yugen.host.port &&
      n.yugen.host.mem_limit_mb >= 128 && n.yugen.host.mem_limit_mb <= 65536 && floor(n.yugen.host.mem_limit_mb) == n.yugen.host.mem_limit_mb &&
      (n.yugen.host.operator == null ? true : alltrue([for v in [n.yugen.host.operator.name, n.yugen.host.operator.jurisdiction, n.yugen.host.operator.contact] : can(regex("^[A-Za-z0-9 ._@:/+,()-]{0,80}$", v))]))
    )])
    error_message = "networks: a yugen host: either per_seed (one { hostname, id } per seed key, no name or id twice) or hostname and id, not both; each hostname a lowercase DNS name, each id 1-8 letters or digits; image pinned by digest; port 1024-65535; mem_limit_mb 128-65536, whole numbers; operator fields at most 80 plain characters."
  }
  validation {
    condition     = length([for k, n in var.networks : k if n.enabled && (n.explorer != null || n.lightwallet != null || n.x402 != null || try(n.yugen.bundler, null) != null || try(n.yugen.host, null) != null)]) <= 1
    error_message = "networks: one explorer, lightwallet, x402, Yugen bundler or Yugen host per host (each owns the host's HTTPS port)."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.rpc_serve == null ? true : (
      length(n.rpc_serve.cidrs) >= 1 && n.node_remote == null && n.profile != "main" &&
      n.explorer == null && n.lightwallet == null && n.x402 == null &&
      alltrue([for c in n.rpc_serve.cidrs : can(cidrhost(c, 0)) && can(regex("^(10\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.|192\\.168\\.)", c))])
    )])
    error_message = "networks: rpc_serve.cidrs: one or more private IPv4 CIDRs (10/8, 172.16/12, 192.168/16: peered VPCs, never a public range); a testnet profile; not beside node_remote, an explorer, a lightwallet or an x402 host (their renders carry no client logins)."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.node_remote == null ? true : (
      can(regex("^[a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64}$", n.node_remote.relay_image)) &&
      ((n.node_remote.host != "") != (length(n.node_remote.per_seed) > 0)) &&
      alltrue([for h in concat(n.node_remote.host == "" ? [] : [n.node_remote.host], values(n.node_remote.per_seed)) :
      can(cidrhost("${h}/32", 0)) && can(regex("^(10\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.|192\\.168\\.)", h))]) &&
      (n.node_remote.zmq_port == null ? true : (n.node_remote.zmq_port >= 1024 && n.node_remote.zmq_port <= 65535 && floor(n.node_remote.zmq_port) == n.node_remote.zmq_port)) &&
      n.profile != "main" && n.attestors == null && try(n.yugen.bundler, null) == null &&
      !try(n.explorer.p2p_inbound, false)
    )])
    error_message = "networks: node_remote: relay_image pinned by digest; host or per_seed (not both), each a private IPv4 address; zmq_port 1024-65535; a testnet profile; never with attestors, a Yugen bundler or explorer.p2p_inbound (there is no node to accept peers)."
  }
  validation {
    condition     = alltrue([for k, n in var.networks : n.seeds == null ? true : length(n.seeds) >= 1 && length(distinct(n.seeds)) == length(n.seeds)])
    error_message = "networks: seeds: one or more distinct host keys (or leave it out: every host)."
  }
  validation {
    condition     = length([for k, n in var.networks : k if n.enabled]) >= 1
    error_message = "networks: at least one network must be enabled."
  }
  validation {
    condition     = length(distinct([for k, n in var.networks : n.profile if n.enabled])) == length([for k, n in var.networks : k if n.enabled])
    error_message = "networks: two enabled networks share a profile (and so its ports and magic)."
  }
  validation {
    condition     = !contains([for k, n in var.networks : n.profile if n.enabled], "main") || length([for k, n in var.networks : k if n.enabled]) == 1
    error_message = "networks: main is a stack of its own (own state, own addresses, own account), never enabled beside a testnet."
  }
  validation {
    condition = alltrue([for k, n in var.networks : n.snapshot == null ? true : (
      n.node_remote == null &&
      can(regex("^https://[A-Za-z0-9._~/%-]+/$", n.snapshot.base_url)) &&
      can(regex("^[0-9a-f]{64}$", n.snapshot.sums_sha256)) &&
      can(regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\\.tar\\.gz$", n.snapshot.tarball)) &&
      n.snapshot.height >= 1 && floor(n.snapshot.height) == n.snapshot.height
    )])
    error_message = "networks: a snapshot never with node_remote; base_url https://.../ (ending in /), sums_sha256 64 lowercase hex, tarball a file name ending in .tar.gz, height a whole number of at least 1."
  }
}

variable "architecture" {
  description = "CPU architecture of the instances and the image: x86_64 or arm64. The image must have a variant for it (the node-image workflow builds linux/amd64 only)."
  type        = string
  default     = "x86_64"
  validation {
    condition     = contains(["x86_64", "arm64"], var.architecture)
    error_message = "architecture: x86_64 or arm64."
  }
}

variable "instance_type" {
  description = "Instance type; must match `architecture` (t3a.* / t3.* for x86_64, t4g.* for arm64). t3a.medium (2 vCPU, 4 GiB) runs the three testnets."
  type        = string
  default     = "t3a.medium"
}

variable "cpu_credits" {
  description = "Burstable CPU credit mode: unlimited lets a first sync or an import run at full speed (a few cents of surplus credits), standard caps the bill and throttles."
  type        = string
  default     = "unlimited"
  validation {
    condition     = contains(["standard", "unlimited"], var.cpu_credits)
    error_message = "cpu_credits: standard or unlimited."
  }
}

variable "ami_id" {
  description = "AMI override. Empty = Canonical's current Ubuntu 24.04 LTS for `architecture`, read from AWS's public SSM parameter at instance creation (later AMI releases never replace a running instance)."
  type        = string
  default     = ""
}

variable "root_volume_size" {
  description = "Root volume (OS, Docker, the images, swap), GiB, gp3, encrypted. Replaced with the instance."
  type        = number
  default     = 20
}

variable "data_volume_size" {
  description = "Data volume (every network's datadir side by side, and the shared verified prefix), GiB, gp3, encrypted. Kept across upgrades, resets and instance replacements. fast: a few GB (the 510,248-block testnet prefix plus the new chain, 1.1 GB framed while it imports, 1.1 GB cache). slow and legacy restore mainnet-prefix-v1: about 23 GB framed per network while it imports, 18.7 GB for its cache, and the imported mainnet history; with the bootstrap on all three, size it as the chart does (120 GiB per mainnet-prefix node) or more."
  type        = number
  default     = 80
}

variable "kms_key_id" {
  description = "KMS key for both volumes. Null = the account's default EBS key (aws/ebs)."
  type        = string
  default     = null
}

variable "swap_mb" {
  description = "Swap file on the root volume, MiB (0 = none). Headroom for three nodes on 4 GiB during imports."
  type        = number
  default     = 4096
}

variable "p2p_ingress_cidrs" {
  description = "Who may open a P2P connection, on each enabled network's port (a network with an explorer: only with explorer.p2p_inbound, which needs this non-empty). Seeds serve everyone: 0.0.0.0/0. Nothing else is ever opened inbound (no SSH, no RPC; management is SSM)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "pool_ingress_cidrs" {
  description = "Who may open a stratum connection to a network's pool (networks.<key>.pool.port). Rented GPU miners connect from arbitrary addresses, so the default is everyone; yolo bounds what a connection can do (README.md, \"The pool\"). Only used where a network has a pool."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  validation {
    condition     = alltrue([for c in var.pool_ingress_cidrs : can(cidrhost(c, 0))])
    error_message = "pool_ingress_cidrs: IPv4 CIDRs."
  }
}

variable "explorer_ingress_cidrs" {
  description = "Who may reach a network's explorer (networks.<key>.explorer) on ports 443 and 80 (80 for the Let's Encrypt HTTP-01 challenge and the redirect to HTTPS). A public explorer: everyone. Only used where a network has an explorer; nothing is opened without one."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  validation {
    condition     = alltrue([for c in var.explorer_ingress_cidrs : can(cidrhost(c, 0))])
    error_message = "explorer_ingress_cidrs: IPv4 CIDRs."
  }
}

variable "explorer_acme_email" {
  description = "The contact an explorer's proxy gives Let's Encrypt for its certificate (optional; empty = none). Pass it from a secret, never commit it. Sensitive: it reaches only the network configs (seedctl renders it into the host's Caddyfile), never a plan line or another output."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = can(regex("^([A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+)?$", var.explorer_acme_email))
    error_message = "explorer_acme_email: empty or an e-mail address."
  }
}

variable "lightwallet_ingress_cidrs" {
  description = "Who may reach a network's light-wallet server (networks.<key>.lightwallet) on ports 443 and 80 (80 for the Let's Encrypt HTTP-01 challenge and the redirect to HTTPS). A public server: everyone. Only used where a network has a lightwallet; nothing is opened without one."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  validation {
    condition     = alltrue([for c in var.lightwallet_ingress_cidrs : can(cidrhost(c, 0))])
    error_message = "lightwallet_ingress_cidrs: IPv4 CIDRs."
  }
}

variable "lightwallet_acme_email" {
  description = "The contact a lightwallet's proxy gives Let's Encrypt for its certificate (optional; empty = none). Pass it from a secret, never commit it. Sensitive: it reaches only the network configs (seedctl renders it into the host's Caddyfile), never a plan line or another output."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = can(regex("^([A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+)?$", var.lightwallet_acme_email))
    error_message = "lightwallet_acme_email: empty or an e-mail address."
  }
}

variable "yugen_ingress_cidrs" {
  description = "Who may reach a network's Yugen bundler or Yugen host (networks.<key>.yugen) on ports 443 and 80 (80: Let's Encrypt's HTTP-01 challenge and the redirect). Provers on rented machines and wallets anywhere: everyone. Only used where a network has a bundler or a host."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  validation {
    condition     = alltrue([for c in var.yugen_ingress_cidrs : can(cidrhost(c, 0))])
    error_message = "yugen_ingress_cidrs: IPv4 CIDRs."
  }
}

variable "yugen_acme_email" {
  description = "The contact a Yugen bundler's or host's proxy gives Let's Encrypt (optional; empty = none). From a secret, never committed. Sensitive: it reaches only the network configs."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = can(regex("^([A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+)?$", var.yugen_acme_email))
    error_message = "yugen_acme_email: empty or an e-mail address."
  }
}

variable "yugen_bundler_auth" {
  description = "The basic-auth credential a Yugen bundler requires of its provers and clients (USER:PASSWORD, yugen-bundlerd --auth), from a secret, never committed; the provers get the same value from theirs. Empty with a bundler is refused. Sensitive: it reaches only the network configs (seedctl writes it to a root-only file)."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = var.yugen_bundler_auth == "" || can(regex("^[A-Za-z0-9._-]{1,32}:[A-Za-z0-9._~-]{24,128}$", var.yugen_bundler_auth))
    error_message = "yugen_bundler_auth: empty or USER:PASSWORD (user 1-32 of A-Za-z0-9._-, password 24-128 of A-Za-z0-9._~-)."
  }
}

variable "rpc_serve_clients" {
  description = "The clients of every node with networks.<key>.rpc_serve: one USER:PASSWORD per client name (lowercase, e.g. explorer, lightwallet, x402, pool, h0, h1), each from its own secret, never committed. The node admits each as an rpcauth login (seedctl writes the salted HMAC to a root-only file; the node's own credential stays the random local one), so one client is revoked alone by removing its entry, or rotated by changing it. Sensitive: it reaches only the network configs."
  type        = map(string)
  default     = {}
  sensitive   = true
  validation {
    condition     = alltrue([for c, a in var.rpc_serve_clients : can(regex("^[a-z0-9-]{1,32}$", c)) && can(regex("^[A-Za-z0-9._-]{1,32}:[A-Za-z0-9._~-]{24,128}$", a)) && split(":", a)[0] != "seed"]) && length(distinct([for a in values(var.rpc_serve_clients) : split(":", a)[0]])) == length(var.rpc_serve_clients)
    error_message = "rpc_serve_clients: each name 1-32 of a-z0-9-, each value USER:PASSWORD (user 1-32 of A-Za-z0-9._-, never seed, no user twice; password 24-128 of A-Za-z0-9._~-)."
  }
}

variable "node_remote_auth" {
  description = "The RPC credential of the remote node of every network with networks.<key>.node_remote (USER:PASSWORD; this client's entry in the serving root's var.rpc_serve_clients), from a secret, never committed. Sensitive: it reaches only the network configs (seedctl writes it to a root-only file)."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = var.node_remote_auth == "" || can(regex("^[A-Za-z0-9._-]{1,32}:[A-Za-z0-9._~-]{24,128}$", var.node_remote_auth))
    error_message = "node_remote_auth: empty or USER:PASSWORD (user 1-32 of A-Za-z0-9._-, password 24-128 of A-Za-z0-9._~-)."
  }
}

variable "node_remote_auth_per_seed" {
  description = "Per host of this root (seed key => USER:PASSWORD), a login of its own on its remote node instead of var.node_remote_auth (a Yugen mailbox pair: H0 and H1 revocable apart). Each the host's entry in its serving root's var.rpc_serve_clients; from secrets, never committed. Sensitive: it reaches only the network configs."
  type        = map(string)
  default     = {}
  sensitive   = true
  validation {
    condition     = alltrue([for s, a in var.node_remote_auth_per_seed : can(regex("^[A-Za-z0-9._-]{1,32}:[A-Za-z0-9._~-]{24,128}$", a))])
    error_message = "node_remote_auth_per_seed: each value USER:PASSWORD (user 1-32 of A-Za-z0-9._-, password 24-128 of A-Za-z0-9._~-)."
  }
}

variable "peer_routes" {
  description = "Routes to peered VPCs: { <destination CIDR> = <VPC peering connection id> }, added to this layer's route table (the caller creates the peering connections; README.md, \"Shared nodes\"). Empty = none."
  type        = map(string)
  default     = {}
  validation {
    condition     = alltrue([for c, p in var.peer_routes : can(cidrhost(c, 0)) && can(regex("^pcx-[0-9a-f]+$", p))])
    error_message = "peer_routes: { IPv4 CIDR = pcx-... }."
  }
}

variable "seed_sizes" {
  description = "Per host of var.seeds: an instance_type or data_volume_size (GiB) other than var.instance_type and var.data_volume_size, e.g. the one seed that runs a Yugen node. A larger data volume is grown in place (seedctl grows the file system at the next apply); a smaller one is refused by EC2. Empty = every host the same."
  type = map(object({
    instance_type    = optional(string)
    data_volume_size = optional(number)
  }))
  default = {}
}

variable "x402_ingress_cidrs" {
  description = "Who may reach a network's x402 host (networks.<key>.x402) on port 443 (80 with tls = false, the only port then). A public demonstration: everyone. Only used where a network has an x402; nothing is opened without one."
  type        = list(string)
  default     = ["0.0.0.0/0"]
  validation {
    condition     = alltrue([for c in var.x402_ingress_cidrs : can(cidrhost(c, 0))])
    error_message = "x402_ingress_cidrs: IPv4 CIDRs."
  }
}

variable "x402_acme_email" {
  description = "The contact an x402 host's proxy gives Let's Encrypt for its certificate (optional; empty = none). Pass it from a secret, never commit it. Sensitive: it reaches only the network configs (seedctl renders it into the host's Caddyfile), never a plan line or another output."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = can(regex("^([A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+)?$", var.x402_acme_email))
    error_message = "x402_acme_email: empty or an e-mail address."
  }
}

variable "extra_args" {
  description = "Appended to ycashd's command line on every network of every host (a network's own extra_args follow it). Each node already gets -port, -externalip=<its address>, -addnode=<the other hosts on that network's port>, the profile's arguments and, on a testnet, -dnsseed=0. The default keeps three nodes inside 4 GiB."
  type        = string
  default     = "-dbcache=256 -maxconnections=64"
  validation {
    condition     = can(regex("^[A-Za-z0-9=:._,/ +-]*$", var.extra_args))
    error_message = "extra_args: letters, digits, spaces and = : . _ , / + - only (no quotes or shell characters)."
  }
}

variable "prefix" {
  description = <<-EOT
    Turns on the bootstrap from the published prefix (bundles/prefix/FORMAT.md, magic-neutral). Each
    profile restores the prefix its chart values file names (charts/ycash-testnet/values-yb-fast.yaml,
    values-yb-slow.yaml, values-legacy.yaml: prefixRestore baseUrl, sha256sums, network, lastHeight):
    fast testnet-prefix-v1 (zcash-testnet 0..510,247), slow and legacy mainnet-prefix-v1
    (ycash-mainnet 0..3,079,999). On a testnet network's empty datadir the host downloads it once into
    a cache per pin, refuses unless SHA256SUMS hashes to the pin, every file checks and the manifest
    names that network and last height, frames it with that network's magic (the profile's,
    locals.tf) and imports it with -loadblock. A reset reuses the verified cache. The fields, when
    set, override the chart's values for the zcash-testnet profile (fast) only. Null = no bootstrap:
    each network syncs from its peers.
  EOT
  type = object({
    base_url    = optional(string)
    sums_sha256 = optional(string)
    last_height = optional(number)
  })
  default = null
  validation {
    condition = var.prefix == null ? true : (
      (var.prefix.base_url == null || can(regex("^https://[A-Za-z0-9._~/%-]+$", coalesce(var.prefix.base_url, "-")))) &&
      (var.prefix.sums_sha256 == null || can(regex("^[0-9a-f]{64}$", coalesce(var.prefix.sums_sha256, "-")))) &&
      (var.prefix.last_height == null || coalesce(var.prefix.last_height, 0) > 0)
    )
    error_message = "prefix: base_url https://..., sums_sha256 64 lowercase hex, last_height > 0."
  }
}

variable "prefix_magic_overrides" {
  description = "Per network key, the magic the prefix is framed with instead of its profile's: only for a node image from before the profiles existed (its compiled testnet magic, fa1af9bf). A wrong magic makes the node skip every framed block."
  type        = map(string)
  default     = {}
  validation {
    condition     = alltrue([for k, m in var.prefix_magic_overrides : can(regex("^[0-9a-f]{8}$", m))])
    error_message = "prefix_magic_overrides: 8 lowercase hex digits each."
  }
}
