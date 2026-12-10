#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
local_ip "$DNS_IP"
# DNS and Polaris share this host. The nft table applies only to queries to DNS_IP:53.
command -v nft >/dev/null || die 'Install the nftables RPM from the offline media'
dir=/etc/iceberg-private-dns
if [[ ! -f $dir/clients.nft ]] && nft list table inet iceberg_private_dns >/dev/null 2>&1; then
    die 'An existing nft table uses the project name; check its owner first'
fi
install -d -m 0755 "$dir"
cat > "$dir/dnsmasq.conf" <<EOF
port=53
listen-address=$DNS_IP
bind-interfaces
no-resolv
no-hosts
no-poll
local=/#/
host-record=$DB_HOST,$DB_IP
host-record=$DNS_HOST,$DNS_IP
host-record=$POLARIS_HOST,$POLARIS_IP
host-record=$MINIO_HOST,$MINIO_IP
host-record=$GLOBAL_HOST,$MINIO_IP
host-record=$REGIONAL_HOST,$MINIO_IP
EOF
/usr/sbin/dnsmasq --test --conf-file="$dir/dnsmasq.conf"
clients=$(printf '%s\n' "$DB_IP" "$DNS_IP" "$POLARIS_IP" "$MINIO_IP" | sort -u | paste -sd, -)
cat > "$dir/clients.nft" <<EOF
add table inet iceberg_private_dns
delete table inet iceberg_private_dns
table inet iceberg_private_dns {
    set project_clients { type ipv4_addr; elements = { $clients }; }
    chain input {
        type filter hook input priority -10; policy accept;
        ip daddr $DNS_IP tcp dport 53 ip saddr != @project_clients counter drop
        ip daddr $DNS_IP udp dport 53 ip saddr != @project_clients counter drop
    }
}
EOF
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
    if dig @"$DNS_IP" +tcp +tries=1 +time=1 +short "$REGIONAL_HOST" A | grep -Fx "$MINIO_IP"; then exit 0; fi
    sleep 1
done
die 'DNS did not return the expected bucket A record'
