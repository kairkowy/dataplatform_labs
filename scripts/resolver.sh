#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
dev=${1:-enp0s5}
uuid=$(nmcli -g GENERAL.CON-UUID device show "$dev")
[[ -n $uuid && $uuid != -- ]] || die "No active profile for $dev"
# 기본 리졸버를 바꾸기 전에 Polaris와 MinIO의 사설 A 레코드가 TCP 53으로 응답하는지 확인한다.
dig @"10.0.123.24" +tcp +short "polaris-443.native-iceberg.test" A | grep -Fx "10.0.123.24"
dig @"10.0.123.24" +tcp +short "iceberg-native-poc.s3.us-east-1.amazonaws.com" A | grep -Fx "10.0.163.202"
# DHCP의 DNS 대신 사설 DNS를 사용하고 use-vc로 리졸버가 TCP 질의를 보내게 한다.
nmcli connection modify "$uuid" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes \
    ipv4.dns "10.0.123.24" ipv4.dns-options 'use-vc,timeout:2,attempts:1'
nmcli device reapply "$dev"
nmcli general reload dns-rc
awk -v ns="10.0.123.24" '$1=="nameserver"{n++; if ($2!=ns) bad=1} END{exit !(n==1 && !bad)}' /etc/resolv.conf || die 'Check NetworkManager DNS ownership and other active profiles; see README.'
grep -Eq '^options .*use-vc' /etc/resolv.conf || die 'TCP resolver option is missing'
for host in "iceberg-native-poc.s3.amazonaws.com" "iceberg-native-poc.s3.us-east-1.amazonaws.com" "ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" "polaris-443.native-iceberg.test"; do
    expected=10.0.163.202
    [[ $host != "polaris-443.native-iceberg.test" ]] || expected=10.0.123.24
    actual=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u)
    [[ $actual == "$expected" ]] || die "$host resolved to $actual instead of $expected"
    printf '%s -> %s\n' "$host" "$actual"
done
