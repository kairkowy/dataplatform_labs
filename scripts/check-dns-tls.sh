#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
for name in "$POLARIS_HOST" "$MINIO_HOST" "$GLOBAL_HOST" "$REGIONAL_HOST"; do
    target=$MINIO_IP
    [[ $name != "$POLARIS_HOST" ]] || target=$POLARIS_IP
    dns=$(dig @"$DNS_IP" +tcp +time=2 +tries=1 +short A "$name" | sort -u)
    os=$(getent ahostsv4 "$name" | awk '{print $1}' | sort -u)
    printf '%-52s DNS=%s OS=%s expected=%s\n' "$name" "$dns" "$os" "$target"
    [[ $dns == "$target" && $os == "$target" ]] || die 'DNS mismatch'
    if awk -v n="$name" '{sub(/#.*/,""); for(i=2;i<=NF;i++) if(tolower($i)==tolower(n)) found=1} END{exit !found}' /etc/hosts; then
        die "$name is also in /etc/hosts; remove the lab mapping to verify DNS"
    fi
    timeout 8 openssl s_client -connect "$name:443" -servername "$name" -verify_hostname "$name" \
        -verify_return_error -CAfile "$CA_FILE" </dev/null >/dev/null
done
