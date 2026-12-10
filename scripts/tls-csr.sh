#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
case ${1:-} in
    minio)
        local_ip 10.0.163.202
        dir=/etc/minio/certs
        key=/etc/minio/certs/private.key
        cn=ai-platform.subnet0lab23ai.labswoko.oraclevcn.com
        # Oracle이 TLS 연결에 쓰는 글로벌·리전 버킷 이름을 모두 MinIO 인증서 SAN에 요청한다.
        san="DNS:ai-platform.subnet0lab23ai.labswoko.oraclevcn.com,DNS:ai-platform,DNS:iceberg-native-poc.s3.amazonaws.com,DNS:iceberg-native-poc.s3.us-east-1.amazonaws.com,IP:10.0.163.202"
        ;;
    polaris)
        local_ip 10.0.123.24
        dir=/etc/polaris/certs
        key=/etc/polaris/certs/native443.key
        cn=polaris-443.native-iceberg.test
        san="DNS:polaris-443.native-iceberg.test,IP:10.0.123.24"
        ;;
    *) die 'Usage: bash scripts/tls-csr.sh minio|polaris' ;;
esac
# 기존 키와 CSR을 먼저 확인한다. 새 개인 키는 이 서버에 두고 CSR을 내부 CA에 전달한다.
[[ ! -e $key && ! -e $dir/server.csr ]] || die "Existing key or CSR in $dir"
install -d -m 0750 "$dir"
umask 077
openssl req -new -newkey rsa:3072 -nodes -sha256 -subj "/CN=$cn" \
    -addext "subjectAltName=$san" -keyout "$key" -out "$dir/server.csr"
printf 'CSR: %s/server.csr\nRequired SAN: %s\n' "$dir" "$san"
