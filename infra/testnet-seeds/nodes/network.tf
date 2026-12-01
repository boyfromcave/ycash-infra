# The seeds' own VPC: one public /24 per zone, an internet gateway, no NAT (nothing here is private,
# and a NAT gateway would cost more than the seeds). It is torn down and rebuilt with the nodes
# layer; the Elastic IPs are regional and do not depend on it.
# No VPC flow logs: the only inbound traffic is public P2P, which the node logs itself; flow logs
# would cost more than they show here.
resource "aws_vpc" "seeds" {
  #checkov:skip=CKV2_AWS_11:public P2P only; flow logs cost more than they show for a testnet seed
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = merge(var.tags, { Name = var.name_prefix })
}

# The VPC's default security group admits nothing (it would otherwise allow all traffic between
# members); every seed uses aws_security_group.seed below.
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.seeds.id
  tags   = merge(var.tags, { Name = "${var.name_prefix}-default-closed" })
}

resource "aws_internet_gateway" "seeds" {
  vpc_id = aws_vpc.seeds.id
  tags   = merge(var.tags, { Name = var.name_prefix })
}

resource "aws_subnet" "public" {
  for_each = { for i, az in var.availability_zones : az => i }

  vpc_id            = aws_vpc.seeds.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, each.value)
  # The seed's address is its Elastic IP, on its network interface before the instance boots.
  map_public_ip_on_launch = false
  tags                    = merge(var.tags, { Name = "${var.name_prefix}-${each.key}" })
}

resource "aws_route_table" "public" {
  #checkov:skip=CKV2_AWS_44:the 0.0.0.0/0 route goes to the internet gateway (public seeds); peering routes are only the peers' own CIDRs (var.peer_routes)
  vpc_id = aws_vpc.seeds.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.seeds.id
  }
  # peered VPCs (var.peer_routes): a shared node's RPC and its clients (README.md, "Shared nodes").
  # Inline, as the default route: a route table with inline routes cannot also have aws_route
  # resources, so the caller passes the routes here rather than creating them beside the table.
  dynamic "route" {
    for_each = var.peer_routes
    content {
      cidr_block                = route.key
      vpc_peering_connection_id = route.value
    }
  }
  tags = merge(var.tags, { Name = var.name_prefix })
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

# Inbound: each enabled network's P2P port (to var.p2p_ingress_cidrs; a network with an explorer only
# with explorer.p2p_inbound, the one case its node's container publishes the port), for a network with a pool its
# stratum port (to var.pool_ingress_cidrs), for a network with an explorer, 443 and 80 (to
# var.explorer_ingress_cidrs; the explorer's proxy is the only listener there) and, for a network
# with a lightwallet, 443 and 80 (to var.lightwallet_ingress_cidrs; its proxy; its node publishes
# no P2P port, so none is opened for it), for a network with an x402, 443 alone (80 alone with tls
# false; to var.x402_ingress_cidrs; its proxy; its certificate comes over the TLS-ALPN challenge, so
# no port 80; its node publishes no P2P port either); nothing else. No
# SSH, no RPC: every node's RPC binds to 127.0.0.1 on its own port (an explorer's node: inside its
# container, reachable only from Inzyght's address), yolo's status page too, and an operator reaches
# a host through SSM, which needs no inbound port. (A shared node's RPC and ZMQ, rpc_serve, are opened
# to peered private CIDRs only: aws_vpc_security_group_ingress_rule.rpc_serve below.) Disabling or removing a network (or its pool or
# explorer) closes its ports.
resource "aws_security_group" "seed" {
  name_prefix = "${var.name_prefix}-"
  description = "Seed hosts: inbound P2P of the enabled networks only, egress open"
  vpc_id      = aws_vpc.seeds.id
  tags        = merge(var.tags, { Name = var.name_prefix })

  lifecycle {
    create_before_destroy = true
    # An explorer's inbound P2P is the published port and the ingress rule together: never one
    # without the other (README.md, "The explorer": "Inbound P2P").
    precondition {
      condition     = alltrue([for k, n in local.enabled : !try(n.explorer.p2p_inbound, false) || length(var.p2p_ingress_cidrs) > 0])
      error_message = "networks: explorer.p2p_inbound publishes the node's P2P port; it needs p2p_ingress_cidrs (empty, the security group would not open it)."
    }
    # A caller may commit the all-zero digest as a placeholder until an image is published (validate
    # passes on it); no plan does.
    precondition {
      condition     = alltrue([for k, n in local.enabled : n.lightwallet == null ? true : !anytrue([for i in [n.lightwallet.image, n.lightwallet.grpcweb_image, n.lightwallet.proxy_image] : can(regex("@sha256:0{64}$", i))])])
      error_message = "networks: a lightwallet image is the all-zero placeholder digest: set the published digest (ycash-infra lightwalletd-image.yml prints it)."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : n.x402 == null ? true : !anytrue([for i in [n.x402.api_image, n.x402.facilitator_image, n.x402.faucet_image, n.x402.proxy_image] : can(regex("@sha256:0{64}$", i))])])
      error_message = "networks: an x402 image is the all-zero placeholder digest: set the published digest (x402-ycash's image workflow for the API and the facilitator, ycash-infra faucet-image.yml for the faucet)."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : n.yugen == null ? true : !anytrue([for i in compact([n.yugen.tools_image, n.yugen.proxy_image, try(n.yugen.host.image, "")]) : can(regex("@sha256:0{64}$", i))]) && !can(regex("^0{64}$", n.yugen.bplan.sums_sha256))])
      error_message = "networks: a yugen image or the bplan pin is the all-zero placeholder: set the published digests (ycash-infra yugen-bundler-image.yml, yugen-hostd-image.yml) and the plan's SHA256SUMS sha256."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : try(n.yugen.host, null) == null ? true : length(n.yugen.host.per_seed) == 0 ? length(var.seeds) == 1 : toset(keys(n.yugen.host.per_seed)) == toset(keys(var.seeds))])
      error_message = "networks: a yugen host's per_seed must name exactly this root's seed keys (or, with hostname and id, the root has one host)."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : try(n.yugen.bundler.activation_height, 1) > 0])
      error_message = "networks: a yugen bundler's activation_height is the placeholder 0: set the network's Yugen height (the release's)."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : try(n.yugen.bundler, null) == null || var.yugen_bundler_auth != ""])
      error_message = "networks: a yugen bundler needs var.yugen_bundler_auth (from a secret): yugen-bundlerd never runs without basic auth on a public name."
    }
    # a shared node (rpc_serve) needs the credential its clients are given; a client of one needs it too
    precondition {
      condition     = alltrue([for k, n in local.enabled : n.rpc_serve == null || length(var.rpc_serve_clients) > 0])
      error_message = "networks: rpc_serve needs var.rpc_serve_clients (from secrets): one credential per client."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : n.node_remote == null || var.node_remote_auth != "" || (length(var.node_remote_auth_per_seed) > 0 && toset(keys(var.node_remote_auth_per_seed)) == toset(keys(var.seeds)))])
      error_message = "networks: node_remote needs var.node_remote_auth, or var.node_remote_auth_per_seed naming exactly this root's seed keys (from secrets): this client's entry in the serving root's rpc_serve_clients."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : n.node_remote == null ? true : !can(regex("@sha256:0{64}$", n.node_remote.relay_image)) && (length(n.node_remote.per_seed) == 0 || toset(keys(n.node_remote.per_seed)) == toset(keys(var.seeds)))])
      error_message = "networks: node_remote.relay_image is the all-zero placeholder digest (set the Envoy digest), or per_seed does not name exactly this root's seed keys."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : n.seeds == null ? true : alltrue([for s in n.seeds : contains(keys(var.seeds), s)])])
      error_message = "networks: seeds names a host that is not in var.seeds."
    }
    precondition {
      condition     = alltrue([for k, n in local.enabled : !try(n.explorer.p2p_inbound, false) || !can(regex("(^| )--?(no)?listen(=[^ ]*)?( |$)", "${var.extra_args} ${n.extra_args}"))])
      error_message = "networks: explorer.p2p_inbound with a -listen (or -nolisten) in extra_args: the node listens by default; drop it, or the port would be opened to a node that does not listen."
    }
  }
}

resource "aws_vpc_security_group_ingress_rule" "p2p" {
  # an attestor host's node (or a light seat host, which has none) accepts no inbound P2P: it dials out
  for_each = { for p in setproduct(sort([for k, n in local.enabled : k if n.node_remote == null && n.lightwallet == null && n.x402 == null && n.attestors == null && (n.explorer == null || try(n.explorer.p2p_inbound, false))]), var.p2p_ingress_cidrs) : "${p[0]} ${p[1]}" => { net = p[0], cidr = p[1] } }

  security_group_id = aws_security_group.seed.id
  description       = "P2P ${each.value.net}"
  ip_protocol       = "tcp"
  from_port         = local.enabled[each.value.net].p2p_port
  to_port           = local.enabled[each.value.net].p2p_port
  cidr_ipv4         = each.value.cidr
  tags              = var.tags
}

resource "aws_vpc_security_group_ingress_rule" "stratum" {
  for_each = { for p in setproduct(sort([for k, n in local.enabled : k if n.pool != null]), var.pool_ingress_cidrs) : "${p[0]} ${p[1]}" => { net = p[0], cidr = p[1] } }

  security_group_id = aws_security_group.seed.id
  description       = "stratum ${each.value.net}"
  ip_protocol       = "tcp"
  from_port         = local.enabled[each.value.net].pool.port
  to_port           = local.enabled[each.value.net].pool.port
  cidr_ipv4         = each.value.cidr
  tags              = var.tags
}

resource "aws_vpc_security_group_ingress_rule" "explorer" {
  #checkov:skip=CKV_AWS_260:a public explorer: port 80 for the Let's Encrypt HTTP-01 challenge and the redirect to HTTPS
  for_each = { for p in setproduct(sort([for k, n in local.enabled : k if n.explorer != null]), [443, 80], var.explorer_ingress_cidrs) : "${p[0]} ${p[1]} ${p[2]}" => { net = p[0], port = p[1], cidr = p[2] } }

  security_group_id = aws_security_group.seed.id
  description       = "explorer ${each.value.net} ${each.value.port == 443 ? "https" : "http (ACME, redirect)"}"
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  cidr_ipv4         = each.value.cidr
  tags              = var.tags
}

resource "aws_vpc_security_group_ingress_rule" "lightwallet" {
  #checkov:skip=CKV_AWS_260:a public light-wallet server: port 80 for the Let's Encrypt HTTP-01 challenge and the redirect to HTTPS
  for_each = { for p in setproduct(sort([for k, n in local.enabled : k if n.lightwallet != null]), [443, 80], var.lightwallet_ingress_cidrs) : "${p[0]} ${p[1]} ${p[2]}" => { net = p[0], port = p[1], cidr = p[2] } }

  security_group_id = aws_security_group.seed.id
  description       = "lightwallet ${each.value.net} ${each.value.port == 443 ? "https (gRPC, gRPC-web)" : "http (ACME, redirect)"}"
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  cidr_ipv4         = each.value.cidr
  tags              = var.tags
}

# A Yugen bundler or host: 443 and 80 (HTTP-01, the redirect) to var.yugen_ingress_cidrs; its proxy is
# the only listener there. Its node keeps the network's P2P port (it is a full Yugen node).
resource "aws_vpc_security_group_ingress_rule" "yugen" {
  #checkov:skip=CKV_AWS_260:a public Yugen bundler or mailbox host: port 80 for the Let's Encrypt HTTP-01 challenge and the redirect to HTTPS
  for_each = { for p in setproduct(sort([for k, n in local.enabled : k if try(n.yugen.bundler, null) != null || try(n.yugen.host, null) != null]), [443, 80], var.yugen_ingress_cidrs) : "${p[0]} ${p[1]} ${p[2]}" => { net = p[0], port = p[1], cidr = p[2] } }

  security_group_id = aws_security_group.seed.id
  description       = "yugen ${each.value.net} ${try(local.enabled[each.value.net].yugen.bundler, null) != null ? "bundler" : "host"} ${each.value.port == 443 ? "https" : "http (ACME, redirect)"}"
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  cidr_ipv4         = each.value.cidr
  tags              = var.tags
}

resource "aws_vpc_security_group_ingress_rule" "x402" {
  #checkov:skip=CKV_AWS_260:a public x402 demonstration: port 80 only when tls is false (a test without a name)
  for_each = { for p in setproduct(sort([for k, n in local.enabled : k if n.x402 != null]), var.x402_ingress_cidrs) : "${p[0]} ${p[1]}" => { net = p[0], cidr = p[1] } }

  security_group_id = aws_security_group.seed.id
  description       = "x402 ${each.value.net} ${local.enabled[each.value.net].x402.tls ? "https" : "http (tls off)"}"
  ip_protocol       = "tcp"
  from_port         = local.enabled[each.value.net].x402.tls ? 443 : 80
  to_port           = local.enabled[each.value.net].x402.tls ? 443 : 80
  cidr_ipv4         = each.value.cidr
  tags              = var.tags
}

# A shared node (networks.<key>.rpc_serve): its RPC port, and with zmq its ZMQ port, to the peered
# clients' CIDRs only (private ranges, the variable's validation); ycashd admits the same CIDRs
# (-rpcallowip) and asks for the credential (README.md, "Shared nodes").
resource "aws_vpc_security_group_ingress_rule" "rpc_serve" {
  for_each = { for p in flatten([for k, n in local.enabled : n.rpc_serve == null ? [] : concat(
    [for c in n.rpc_serve.cidrs : { net = k, what = "rpc", port = n.rpc_port, cidr = c }],
    n.rpc_serve.zmq ? [for c in n.rpc_serve.cidrs : { net = k, what = "zmq", port = coalesce(n.zmq, 28332), cidr = c }] : [],
  )]) : "${p.net} ${p.what} ${p.cidr}" => p }

  security_group_id = aws_security_group.seed.id
  description       = "shared node ${each.value.net} ${each.value.what} (peered VPC)"
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  cidr_ipv4         = each.value.cidr
  tags              = var.tags
}

# Egress open: P2P to any peer, the image registry, the package mirror, the prefix release and the
# SSM endpoints.
resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.seed.id
  description       = "all outbound"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  tags              = var.tags
}
