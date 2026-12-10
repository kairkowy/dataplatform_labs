#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
role=${1:-}
dir=/etc/iceberg-lab
tls=$dir/tls
case "$role" in
    minio) local_ip "$MINIO_IP"; account lake-minio; user=lake-minio; hosts=("$MINIO_HOST" "$GLOBAL_HOST" "$REGIONAL_HOST");;
    polaris) local_ip "$POLARIS_IP"; account lake-polaris; user=lake-polaris; hosts=("$POLARIS_HOST");;
    *) die 'Usage: bash scripts/services.sh minio|polaris' ;;
esac
for host in "${hosts[@]}"; do
    openssl x509 -in "$tls/public.crt" -noout -checkhost "$host" | grep -F 'does match' >/dev/null || die "TLS SAN does not cover $host"
done
certpub=$(openssl x509 -in "$tls/public.crt" -pubkey -noout)
keypub=$(openssl pkey -in "$tls/private.key" -pubout)
[[ $certpub == "$keypub" ]] || die 'Certificate and private key do not match'
chown root:"$user" "$tls" "$tls/private.key"
chmod 0750 "$tls"
chmod 0640 "$tls/private.key"
chmod 0644 "$tls/public.crt" "$CA_FILE"
envfile=$dir/$role.env
after=network-online.target
if [[ $role == minio ]]; then
    [[ -x /usr/local/bin/minio ]] || die 'Install offline minio binary first'
    install -d -m 0750 -o root -g "$user" "$tls/CAs"
    install -d -m 0750 -o "$user" -g "$user" /srv/minio/iceberg
    if [[ ! -e $envfile ]]; then
        password=$(secret 'New MinIO lab-admin password')
        (umask 077; printf 'MINIO_ROOT_USER=lab-admin\nMINIO_ROOT_PASSWORD=%s\n' "$password" > "$envfile")
    fi
    start="/usr/local/bin/minio server --address $MINIO_IP:443 --console-address 127.0.0.1:9001 --certs-dir $tls /srv/minio/iceberg"
    settings="Environment=MINIO_DOMAIN=s3.amazonaws.com,s3.$REGION.amazonaws.com
Environment=MINIO_SITE_REGION=$REGION"
else
    [[ -x /opt/polaris/bin/server && -x $JAVA_HOME/bin/java ]] || die 'Check Polaris distribution and JAVA_HOME'
    # Public CA certificates belong in the JVM default trust store (README).
    if [[ ! -e $envfile ]]; then
        oauth=$(secret 'Polaris bootstrap OAuth secret for lab-admin')
        s3=$(secret 'MinIO password for lake-writer')
        (umask 077; printf 'POLARIS_BOOTSTRAP_CREDENTIALS=POLARIS,lab-admin,%s\nAWS_ACCESS_KEY_ID=lake-writer\nAWS_SECRET_ACCESS_KEY=%s\n' "$oauth" "$s3" > "$envfile")
    fi
    after="network-online.target iceberg-dns.service"
    printf 'nameserver %s\noptions use-vc timeout:2 attempts:1\n' "$DNS_IP" > "$dir/polaris-resolv.conf"
    chmod 0644 "$dir/polaris-resolv.conf"
    install -d -o "$user" -g "$user" -m 0750 /opt/polaris/server/logs
    start=/opt/polaris/bin/server
    settings="BindReadOnlyPaths=$dir/polaris-resolv.conf:/etc/resolv.conf
Environment=JAVA_HOME=$JAVA_HOME
Environment=AWS_REGION=$REGION
Environment=POLARIS_REALM_CONTEXT_REALMS=POLARIS
Environment=POLARIS_PERSISTENCE_TYPE=in-memory
Environment=POLARIS_SECRETS_MANAGER_TYPE=in-memory
Environment=QUARKUS_HTTP_HOST=$POLARIS_IP
Environment=QUARKUS_HTTP_SSL_PORT=443
Environment=QUARKUS_HTTP_INSECURE_REQUESTS=disabled
Environment=QUARKUS_HTTP_SSL_CERTIFICATE_FILES=$tls/public.crt
Environment=QUARKUS_HTTP_SSL_CERTIFICATE_KEY_FILES=$tls/private.key
Environment=QUARKUS_MANAGEMENT_HOST=127.0.0.1
Environment=QUARKUS_OTEL_SDK_DISABLED=true"
fi
cat > "/etc/systemd/system/iceberg-$role.service" <<EOF
[Unit]
Description=Iceberg lab $role
After=$after
Wants=$after
[Service]
User=$user
Group=$user
StateDirectory=iceberg-$role
WorkingDirectory=/var/lib/iceberg-$role
EnvironmentFile=$envfile
$settings
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=$start
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now "iceberg-$role"
systemctl is-active "iceberg-$role"
