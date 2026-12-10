#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
local_ip "10.0.123.24"
# aiagent에서 DNS와 Polaris를 함께 실행한다. 아래 접근 규칙은 DNS 사설 IP의 53번 포트에 적용한다.
command -v nft >/dev/null || die 'Install the nftables RPM from the offline media'
dir=/etc/iceberg-private-dns
if [[ ! -f $dir/clients.nft ]] && nft list table inet iceberg_private_dns >/dev/null 2>&1; then
    die 'An existing nft table uses the project name; check its owner first'
fi
install -d -m 0755 "$dir"
# 외부 DNS로 전달하지 않는다. 글로벌·리전 버킷 이름 모두 MinIO 사설 IP를 반환하며 객체 경로는 그대로 유지된다.
cat > "$dir/dnsmasq.conf" <<EOF
port=53
listen-address=10.0.123.24
bind-interfaces
no-resolv
no-hosts
no-poll
local=/#/
host-record=db-26-2.subnet0lab23ai.labswoko.oraclevcn.com,10.0.19.2
host-record=dns.native-iceberg.test,10.0.123.24
host-record=aiagent.subnet0lab23ai.labswoko.oraclevcn.com,10.0.123.24
cname=ai-platform,ai-platform.subnet0lab23ai.labswoko.oraclevcn.com
host-record=polaris-443.native-iceberg.test,10.0.123.24
host-record=ai-platform.subnet0lab23ai.labswoko.oraclevcn.com,10.0.163.202
host-record=iceberg-native-poc.s3.amazonaws.com,10.0.163.202
host-record=iceberg-native-poc.s3.us-east-1.amazonaws.com,10.0.163.202
EOF
/usr/sbin/dnsmasq --test --conf-file="$dir/dnsmasq.conf"
cat > "$dir/clients.nft" <<EOF
add table inet iceberg_private_dns
delete table inet iceberg_private_dns
table inet iceberg_private_dns {
    set project_clients { type ipv4_addr; elements = { 10.0.19.2, 10.0.123.24, 10.0.163.202 }; }
    chain input {
        type filter hook input priority -10; policy accept;
        ip daddr 10.0.123.24 tcp dport 53 ip saddr != @project_clients counter drop
        ip daddr 10.0.123.24 udp dport 53 ip saddr != @project_clients counter drop
    }
}
EOF
# 서비스 시작 전에 세 프로젝트 서버만 허용하는 DNS 접근 규칙의 구문을 검사한다.
nft -c -f "$dir/clients.nft"
cat > /etc/systemd/system/iceberg-dns-clients.service <<'EOF'
[Unit]
Description=Restrict project DNS to the configured private clients
Before=iceberg-dns.service
[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f /etc/iceberg-private-dns/clients.nft
ExecReload=/usr/sbin/nft -f /etc/iceberg-private-dns/clients.nft
ExecStop=/usr/sbin/nft delete table inet iceberg_private_dns
RemainAfterExit=yes
EOF
cat > /etc/systemd/system/iceberg-dns.service <<'EOF'
[Unit]
Description=Private DNS for Oracle Iceberg
After=network-online.target iceberg-dns-clients.service
Wants=network-online.target
Requires=iceberg-dns-clients.service
[Service]
User=nobody
Group=nobody
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --pid-file= --conf-file=/etc/iceberg-private-dns/dnsmasq.conf
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
if systemctl is-active --quiet iceberg-dns-clients; then systemctl reload iceberg-dns-clients; fi
systemctl enable iceberg-dns
systemctl restart iceberg-dns
for attempt in {1..10}; do
    if dig @"10.0.123.24" +tcp +tries=1 +time=1 +short "iceberg-native-poc.s3.us-east-1.amazonaws.com" A | grep -Fx "10.0.163.202"; then exit 0; fi
    sleep 1
done
die 'DNS did not return the expected bucket A record'
