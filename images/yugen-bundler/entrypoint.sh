#!/bin/sh
# Copyright (c) 2026 The Ycash developers
# Distributed under the MIT software license, see the accompanying
# file LICENSE or https://www.opensource.org/licenses/mit-license.php .
#
# yugen-bundlerd with its two credentials from a file, never from the host's command line or an
# environment variable: /etc/yugen/bundler.conf (seedctl-yugen writes it, readable by this uid only)
# holds NODE_AUTH=user:password (the node's RPC) and AUTH=user:password (what provers and clients
# must send). Lines are read as data, never sourced. Without the file the arguments pass unchanged.
set -eu
conf=${BUNDLER_CONF:-/etc/yugen/bundler.conf}
if [ -r "$conf" ]; then
  node_auth=$(sed -n 's/^NODE_AUTH=//p' "$conf" | head -n 1)
  auth=$(sed -n 's/^AUTH=//p' "$conf" | head -n 1)
  if [ -z "$node_auth" ] || [ -z "$auth" ]; then echo "yugen-bundler: $conf needs NODE_AUTH and AUTH" >&2; exit 64; fi
  exec /usr/local/bin/yugen-bundlerd --node-auth "$node_auth" --auth "$auth" "$@"
fi
exec /usr/local/bin/yugen-bundlerd "$@"
