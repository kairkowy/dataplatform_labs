#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
role=${1:-}
case "$role" in
    minio)
        local_ip 10.0.163.202
        user=minio
        tls=/etc/minio/certs
        cert=/etc/minio/certs/public.crt
        key=/etc/minio/certs/private.key
        hosts=("ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" "iceberg-native-poc.s3.amazonaws.com" "iceberg-native-poc.s3.us-east-1.amazonaws.com")
        ;;
    polaris)
        local_ip 10.0.123.24
        user=polaris
        tls=/etc/polaris/certs
        cert=/etc/polaris/certs/native443.crt
        key=/etc/polaris/certs/native443.key
        hosts=("polaris-443.native-iceberg.test")
        ;;
    *) die 'Usage: bash scripts/services.sh minio|polaris' ;;
esac
# 기존 서비스가 있으면 설치된 유닛과 그 설정으로 기동한다. 아래의 새 유닛 작성은 최초 설치용이다.
if systemctl cat "$role-native.service" >/dev/null 2>&1; then
    systemctl enable --now "$role-native.service"
    systemctl is-active "$role-native.service"
    exit 0
fi
account "$user"
for host in "${hosts[@]}"; do
    openssl x509 -in "$cert" -noout -checkhost "$host" | grep -F 'does match' >/dev/null || die "TLS SAN does not cover $host"
done
certpub=$(openssl x509 -in "$cert" -pubkey -noout)
keypub=$(openssl pkey -in "$key" -pubout)
[[ $certpub == "$keypub" ]] || die 'Certificate and private key do not match'
chown root:"$user" "$tls" "$key"
chmod 0750 "$tls"
chmod 0640 "$key"
chmod 0644 "$cert"

after=network-online.target
if [[ $role == minio ]]; then
    [[ -x /usr/local/bin/minio ]] || die 'Install the offline MinIO binary first'
    envfile=/etc/minio/minio.env
    install -d -m 0750 -o minio -g minio /var/lib/minio /data/minio
    if [[ ! -e $envfile ]]; then
        # 최초 설정한 값은 ai-platform의 /etc/minio/minio.env에 MINIO_ROOT_USER, MINIO_ROOT_PASSWORD로 저장된다.
        id=$(access_id 'New MinIO root access key ID')
        pw=$(secret 'New MinIO root secret key')
        (umask 077; printf 'MINIO_ROOT_USER=%s\nMINIO_ROOT_PASSWORD=%s\n' "$id" "$pw" > "$envfile")
        unset id pw
    fi
    start="/usr/local/bin/minio server --address 10.0.163.202:443 --console-address 127.0.0.1:9001 --certs-dir /etc/minio/certs /data/minio"
    # MinIO는 두 도메인 접미사 앞의 이름을 버킷으로 인식한다. 사이트 리전은 S3 서명에 사용된다.
    settings="Environment=MINIO_DOMAIN=s3.amazonaws.com,s3.us-east-1.amazonaws.com
Environment=MINIO_SITE_REGION=us-east-1"
else
    [[ -x /opt/polaris/bin/server && -x /opt/polaris-java21/bin/java ]] || die 'Install the offline Polaris and Java 21 distributions first'
    envfile=/etc/polaris/polaris.env
    if [[ ! -e $envfile ]]; then
        # Polaris의 토큰 발급용 비밀값과 MinIO 쓰기용 S3 키를 각각 입력한다.
        # 기존 관리자 secret은 aiagent의 /etc/polaris/bootstrap/polaris-auth.env에 있는 POLARIS_ROOT_CLIENT_SECRET이다.
        # Writer 키는 ai-platform의 /home/opc/native-iceberg-poc/config/polaris-s3.env에 있는 POLARIS_S3_ACCESS_KEY, POLARIS_S3_SECRET_KEY이다.
        oauth=$(secret 'Polaris OAuth secret for principal root')
        id=$(access_id 'MinIO writer access key ID')
        pw=$(secret 'MinIO writer secret key')
        (umask 077; printf 'POLARIS_BOOTSTRAP_CREDENTIALS=POLARIS,root,%s\nAWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$oauth" "$id" "$pw" > "$envfile")
        unset oauth id pw
    fi
    # Polaris 프로세스가 사설 DNS를 사용하도록 서비스 전용 resolv.conf를 준비한다.
    after="network-online.target iceberg-dns.service"
    printf 'nameserver 10.0.123.24\noptions use-vc timeout:2 attempts:1\n' > /etc/polaris/private-resolv.conf
    chmod 0644 /etc/polaris/private-resolv.conf
    install -d -o polaris -g polaris -m 0750 /var/lib/polaris /opt/polaris/server/logs
    start=/opt/polaris/bin/server
    settings="BindReadOnlyPaths=/etc/polaris/private-resolv.conf:/etc/resolv.conf
Environment=JAVA_HOME=/opt/polaris-java21
Environment=AWS_REGION=us-east-1
Environment=POLARIS_REALM_CONTEXT_REALMS=POLARIS
Environment=POLARIS_PERSISTENCE_TYPE=in-memory
Environment=POLARIS_SECRETS_MANAGER_TYPE=in-memory
Environment=QUARKUS_HTTP_HOST=10.0.123.24
Environment=QUARKUS_HTTP_SSL_PORT=443
Environment=QUARKUS_HTTP_INSECURE_REQUESTS=disabled
Environment=QUARKUS_HTTP_SSL_CERTIFICATE_FILES=/etc/polaris/certs/native443.crt
Environment=QUARKUS_HTTP_SSL_CERTIFICATE_KEY_FILES=/etc/polaris/certs/native443.key
Environment=QUARKUS_MANAGEMENT_HOST=127.0.0.1
Environment=QUARKUS_MANAGEMENT_PORT=8182
Environment=QUARKUS_OTEL_SDK_DISABLED=true"
fi
cat > "/etc/systemd/system/$role-native.service" <<EOF
[Unit]
Description=Native Iceberg lab $role
After=$after
Wants=$after
[Service]
User=$user
Group=$user
WorkingDirectory=/var/lib/$user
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
systemctl enable --now "$role-native.service"
systemctl is-active "$role-native.service"
