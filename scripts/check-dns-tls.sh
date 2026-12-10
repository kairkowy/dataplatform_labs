#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
for name in "polaris-443.native-iceberg.test" "ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" "iceberg-native-poc.s3.amazonaws.com" "iceberg-native-poc.s3.us-east-1.amazonaws.com"; do
    target=10.0.163.202
    [[ $name != "polaris-443.native-iceberg.test" ]] || target=10.0.123.24
    # DNS 서버의 A 레코드와 이 호스트의 실제 이름 해석 결과가 모두 예상 사설 IP여야 한다.
    dns=$(dig @"10.0.123.24" +tcp +time=2 +tries=1 +short A "$name" | sort -u)
    os=$(getent ahostsv4 "$name" | awk '{print $1}' | sort -u)
    printf '%-52s DNS=%s OS=%s expected=%s\n' "$name" "$dns" "$os" "$target"
    [[ $dns == "$target" && $os == "$target" ]] || die 'DNS mismatch'
    if awk -v n="$name" '{sub(/#.*/,""); for(i=2;i<=NF;i++) if(tolower($i)==tolower(n)) found=1} END{exit !found}' /etc/hosts; then
        die "$name is also in /etc/hosts; remove the lab mapping to verify DNS"
    fi
    # Oracle이 보내는 호스트명을 SNI로 전달하고, 그 이름과 내부 CA의 서명 체인을 함께 검사한다.
    timeout 8 openssl s_client -connect "$name:443" -servername "$name" -verify_hostname "$name" \
        -verify_return_error -CAfile "/home/oracle/native-iceberg-poc/certs/native-poc-ca.crt" </dev/null >/dev/null
done
