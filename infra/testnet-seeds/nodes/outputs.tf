output "public_ips" {
  description = "Per host: the public address (the Elastic IP)."
  value       = { for k, s in var.seeds : k => s.public_ip }
}

output "fixed_seeds" {
  description = "Per enabled network: every host as <address>:<port>, sorted: the list that goes into that profile's fixed seeds in the node."
  value       = { for k, n in local.enabled : k => sort([for s in local.seed_keys : "${var.seeds[s].public_ip}:${n.p2p_port}"]) }
}

output "instance_ids" {
  description = "Per host: the instance id (the SSM target: aws ssm start-session --target <id>)."
  value       = { for k, i in aws_instance.seed : k => i.id }
}

output "networks" {
  description = "Per enabled network: profile, ports and image, and its pool's stratum port and image when it has one (what network_configs carries, readable)."
  value = { for k, c in local.network_config : k => {
    profile   = c.profile, p2p_port = c.p2p_port, rpc_port = c.rpc_port, image = c.image,
    pool_port = c.pool == null ? null : c.pool.port, pool_image = c.pool == null ? null : c.pool.image
  } }
}

output "network_configs" {
  description = "Per enabled network: the config seedctl applies (`seedctl apply <key> <value>`), base64 of canonical JSON. Holds addresses, ports, image references and an explorer's certificate contact, no secret; sensitive (the caller's root marks it sensitive too)."
  value       = { for k, c in local.network_config : k => base64encode(jsonencode(c)) }
  # an explorer's certificate contact (var.explorer_acme_email, sensitive) is in it
  sensitive = true
}

output "all_networks_config" {
  description = "Every enabled network's config in one value, for `seedctl sync <value>` (it also stops networks no longer listed)."
  value       = base64encode(jsonencode(local.network_config))
  sensitive   = true
}

output "seedctl" {
  description = "This module's files/seedctl, gzip + base64: the deploy workflow installs it on every host before it runs a command, so a module update needs no new instance."
  value       = base64gzip(local.seedctl)
}

output "explorers" {
  description = "Per enabled network with an explorer: its public name and how its Inzyght image is made (no e-mail address, no secret)."
  value = { for k, n in local.enabled : k => {
    hostname = n.explorer.hostname
    url      = "${n.explorer.tls ? "https" : "http"}://${n.explorer.hostname}/"
    inzyght  = n.explorer.build == null ? n.explorer.image : "built on the host from ${n.explorer.build.repo} at ${n.explorer.build.commit}"
  } if n.explorer != null }
}

output "host_files" {
  description = "The files seedctl needs for an apply or a reset beyond itself (the prefix tools; for an explorer, seedctl-explorer and in build mode the Inzyght build context; for a lightwallet, seedctl-lightwallet; for an x402 host, seedctl-x402; for a pool with quotes, seedctl-quote; for attestors, seedctl-attest; for a Yugen node, seedctl-yugen), as one JSON map of name to { mode, content }, gzip + base64: the deploy workflow hands it to `seedctl install-files` before every run, as it installs seedctl. Empty when there are none. No secret."
  value       = length(local.host_files) == 0 ? "" : base64gzip(jsonencode(local.host_files))
}

output "lightwallets" {
  description = "Per enabled network with a lightwallet: its public name and how to reach it, native gRPC (the apps: host:port) and gRPC-web (the web wallet: a URL); no e-mail address, no secret."
  value = { for k, n in local.enabled : k => {
    hostname     = n.lightwallet.hostname
    grpc         = "${n.lightwallet.hostname}:${n.lightwallet.tls ? 443 : 80}"
    url          = "${n.lightwallet.tls ? "https" : "http"}://${n.lightwallet.hostname}"
    tls          = n.lightwallet.tls
    lightwalletd = n.lightwallet.image
  } if n.lightwallet != null }
}

output "attestors" {
  description = "Per enabled network with attestors: the backend, the image and the seats this host holds (seq and member key: public; the keys are never in Terraform). A caller with several attestor hosts checks across them that no seq or key appears twice."
  value = { for k, n in local.enabled : k => {
    backend = n.attestors.backend
    image   = n.attestors.image
    seats   = [for s in n.attestors.seats : { seq = s.seq, memberkey = s.memberkey }]
  } if n.attestors != null }
}

output "x402s" {
  description = "Per enabled network with an x402: its public name, its URL and the images it runs; no e-mail address, no secret (the faucet's addresses are made on the host: seedctl status)."
  value = { for k, n in local.enabled : k => {
    hostname    = n.x402.hostname
    url         = "${n.x402.tls ? "https" : "http"}://${n.x402.hostname}"
    faucet      = "${n.x402.tls ? "https" : "http"}://${n.x402.hostname}/faucet/"
    api         = n.x402.api_image
    facilitator = n.x402.facilitator_image
    faucet_img  = n.x402.faucet_image
  } if n.x402 != null }
}

output "yugens" {
  description = "Per enabled network with a yugen: its bundler's or host's public URL and the images it runs; no credential, no e-mail address."
  value = { for k, n in local.enabled : k => {
    tools   = n.yugen.tools_image
    bundler = n.yugen.bundler == null ? null : "https://${n.yugen.bundler.hostname}"
    # the open wallet route (no credential), when the bundler has one
    bundler_wallet = try(n.yugen.bundler.wallet, null) == null ? null : "https://${n.yugen.bundler.hostname}/wallet"
    host = n.yugen.host == null ? null : {
      image = n.yugen.host.image
      hosts = length(n.yugen.host.per_seed) > 0 ? { for s, h in n.yugen.host.per_seed : s => { id = h.id, url = "https://${h.hostname}" } } : { for s in local.seed_keys : s => { id = n.yugen.host.id, url = "https://${n.yugen.host.hostname}" } }
    }
  } if n.yugen != null }
}

output "private_ips" {
  description = "Per host: its private address in this layer's VPC (a shared node's address for its clients' node_remote; README.md, \"Shared nodes\")."
  value       = { for k, i in aws_network_interface.seed : k => i.private_ip }
}

output "vpc" {
  description = "This layer's VPC: id, CIDR and the route table, for the caller's VPC peering (README.md, \"Shared nodes\")."
  value       = { id = aws_vpc.seeds.id, cidr = aws_vpc.seeds.cidr_block, route_table_id = aws_route_table.public.id }
}
