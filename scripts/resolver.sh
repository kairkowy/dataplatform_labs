#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
dev=${1:?Usage: bash scripts/resolver.sh NIC}
uuid=$(nmcli -g GENERAL.CON-UUID device show "$dev")
[[ -n $uuid && $uuid != -- ]] || die "No active profile for $dev"
dig @"$DNS_IP" +tcp +short "$POLARIS_HOST" A | grep -Fx "$POLARIS_IP"
dig @"$DNS_IP" +tcp +short "$REGIONAL_HOST" A | grep -Fx "$MINIO_IP"
nmcli connection modify "$uuid" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes \
    ipv4.dns "$DNS_IP" ipv4.dns-options 'use-vc,timeout:2,attempts:1'
nmcli device reapply "$dev"
nmcli general reload dns-rc
awk -v ns="$DNS_IP" '$1=="nameserver"{n++; if ($2!=ns) bad=1} END{exit !(n==1 && !bad)}' /etc/resolv.conf || die 'Check NetworkManager DNS ownership and other active profiles; see README.'
grep -Eq '^options .*use-vc' /etc/resolv.conf || die 'TCP resolver option is missing'
for host in "$GLOBAL_HOST" "$REGIONAL_HOST" "$MINIO_HOST" "$POLARIS_HOST"; do
    expected=$MINIO_IP
    [[ $host != "$POLARIS_HOST" ]] || expected=$POLARIS_IP
    actual=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u)
    [[ $actual == "$expected" ]] || die "$host resolved to $actual instead of $expected"
    printf '%s -> %s\n' "$host" "$actual"
done
