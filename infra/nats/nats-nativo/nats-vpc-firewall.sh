#!/usr/bin/env bash
set -euo pipefail

die() { printf 'nats-vpc-firewall: %s\n' "$1" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || die 'must run as root'
[[ $# -eq 1 && ( $1 == add || $1 == remove ) ]] || die 'expected add or remove'
[[ ${NATS_VPC_INTERFACE:-} =~ ^[A-Za-z0-9_.:-]{1,32}$ ]] || die 'invalid private interface'
[[ ${NATS_VPC_CIDR:-} =~ ^10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/([8-9]|1[0-6])$ ]] || die 'invalid private VPC CIDR'

IPTABLES=$(command -v iptables) || die 'iptables is required'
RULE=(-i "$NATS_VPC_INTERFACE" -s "$NATS_VPC_CIDR" -p tcp --dport 4222 -m comment --comment pay-core-NATS-VPC-4222 -j ACCEPT)
if [[ $1 == add ]]; then
  "$IPTABLES" -C INPUT "${RULE[@]}" 2>/dev/null || "$IPTABLES" -I INPUT 1 "${RULE[@]}"
else
  "$IPTABLES" -C INPUT "${RULE[@]}" 2>/dev/null && "$IPTABLES" -D INPUT "${RULE[@]}" || true
fi
