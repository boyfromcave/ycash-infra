#!/bin/sh
# Copyright (c) 2026 The Ycash developers
# Distributed under the MIT software license, see the accompanying
# file LICENSE or https://www.opensource.org/licenses/mit-license.php .
#
# yugen-hostd with the node's RPC credential from a file, never from the host's command line or an
# environment variable: /etc/yugen/hostd.conf (seedctl-yugen writes it, readable by this uid only)
# holds RPCUSER= and RPCPASSWORD=, read as data, never sourced. Refuses -debug_log_queries: it writes
# the clients' DPF keys to the log, which breaks two-server PIR privacy (devnet only).
set -eu
for a in "$@"; do
  case $a in -debug_log_queries=0 | -debug_log_queries=false) ;; -debug_log_queries*) echo "yugen-hostd: -debug_log_queries is for the devnet only; refused" >&2; exit 64 ;; esac
done
conf=${HOSTD_CONF:-/etc/yugen/hostd.conf}
if [ -r "$conf" ]; then
  user=$(sed -n 's/^RPCUSER=//p' "$conf" | head -n 1)
  pass=$(sed -n 's/^RPCPASSWORD=//p' "$conf" | head -n 1)
  if [ -z "$user" ] || [ -z "$pass" ]; then echo "yugen-hostd: $conf needs RPCUSER and RPCPASSWORD" >&2; exit 64; fi
  exec /usr/local/bin/yugen-hostd "$@" "-rpcuser=$user" "-rpcpassword=$pass"
fi
exec /usr/local/bin/yugen-hostd "$@"
