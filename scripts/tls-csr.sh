#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
case ${1:-} in
    minio) local_ip "$MINIO_IP"; cn=$MINIO_HOST; san="DNS:$cn,DNS:$GLOBAL_HOST,DNS:$REGIONAL_HOST" ;;
    polaris) local_ip "$POLARIS_IP"; cn=$POLARIS_HOST; san="DNS:$cn" ;;
    *) die 'Usage: bash scripts/tls-csr.sh minio|polaris' ;;
esac
dir=/etc/iceberg-lab/tls
install -d -m 0750 "$dir"
umask 077
[[ ! -e $dir/private.key ]] || die "Existing private key at $dir/private.key"
openssl req -new -newkey rsa:3072 -nodes -sha256 -subj "/CN=$cn" \
    -addext "subjectAltName=$san" -keyout "$dir/private.key" -out "$dir/server.csr"
printf 'CSR: %s/server.csr\nRequired SAN: %s\n' "$dir" "$san"
