# 폐쇄망 사설 DNS와 HTTPS 연결 검증

[전체 구성과 실행 순서](../README.md#prepare)

<a id="dns"></a>

## 4. 사설 DNS 구성

**구성 서버**　DNS는 Polaris VM `aiagent`의 `10.0.123.24:53`에서 서비스한다. DB와 MinIO VM은 OS 리졸버를, 같은 VM에 있는 Polaris는 서비스 전용 리졸버를 사용한다.

### Oracle이 MinIO에서 파일 하나를 읽는 경로

> [!IMPORTANT]
> **버킷의 저장 위치는 `s3://iceberg-native-poc/`이다.** 이 구성에서 `amazonaws.com`은 Oracle이 HTTPS 요청을 만들 때 사용하는 호스트명에 나타난다. 사설 DNS는 그 이름에 **Object storage VM의 사설 IP**를 응답한다.

아래는 실제 리전 `us-east-1`에서 동일한 Parquet 파일을 가리키는 두 주소와 실제 연결 목적지다. 파일명은 검증 VM의 외부 테이블에서 확인한 값이다.

| 어느 단계에서 보는 값인가 | 예시 |
| --- | --- |
| Iceberg 메타데이터에 기록된 파일 위치 | `s3://iceberg-native-poc/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet` |
| Oracle이 서명하고 요청하는 URL | `https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet` |
| DB서버 VM이 TLS 연결을 여는 목적지 | `10.0.163.202:443` · Object storage VM의 MinIO |

DB서버 VM은 Polaris에서 현재 스냅샷을 조회한 뒤 MinIO에서 파일을 직접 읽는다. DNS 질의에는 HTTPS URL의 **호스트명**만 들어간다. DNS 응답을 받은 뒤에도 TLS 서버 이름(SNI), HTTP `Host`, SigV4 서명에 쓰인 호스트명과 객체 경로는 유지된다. 따라서 MinIO가 원래 버킷 이름으로 요청을 받아 서명을 검증할 수 있다.

**버킷마다 두 개의 정확한 A 레코드를 등록한다.** 이 실습에서는 Oracle이 버킷 탐색에 글로벌 이름을, 파일 읽기에 리전 이름을 사용했다. `ai-platform.subnet0lab23ai.labswoko.oraclevcn.com`는 Polaris와 작성기가 사용하는 내부 엔드포인트다.

| DB 또는 Polaris가 질의할 A 이름 | 실제 A 응답 | 쓰임 |
| --- | --- | --- |
| `polaris-443.native-iceberg.test` | `10.0.123.24` | Oracle의 OAuth 및 Iceberg REST 카탈로그 |
| `ai-platform.subnet0lab23ai.labswoko.oraclevcn.com` | `10.0.163.202` | Polaris의 내부 S3 엔드포인트와 작성기 |
| `iceberg-native-poc.s3.amazonaws.com` | `10.0.163.202` | Oracle의 버킷 탐색 |
| `iceberg-native-poc.s3.us-east-1.amazonaws.com` | `10.0.163.202` | Oracle의 메타데이터·manifest·Parquet 읽기 |

**같은 버킷 이름을 사용하는 네 곳**

| 설정 지점 | 예시 값과 역할 |
| --- | --- |
| 사설 DNS (Polaris VM) | 위 표의 글로벌·리전 버킷 이름 두 개의 A 응답을 모두 `10.0.163.202`으로 지정한다. |
| MinIO 인증서 (Object storage VM) | SAN에 두 버킷 FQDN과 내부 이름 `ai-platform.subnet0lab23ai.labswoko.oraclevcn.com`를 포함한다. Oracle Wallet은 이 인증서의 발급 CA를 신뢰해야 한다. |
| MinIO 가상 호스트 (Object storage VM) | `MINIO_DOMAIN=s3.amazonaws.com,s3.us-east-1.amazonaws.com`을 설정한다. MinIO는 요청 호스트의 도메인 접미사 앞에 붙은 `iceberg-native-poc`을 버킷 이름으로 인식한다. |
| Oracle 네트워크 ACL (DB서버 VM) | 두 버킷 FQDN과 Polaris FQDN에 대한 HTTPS 443 접근을 구성한다. 이 실습의 ACE 권한명은 `HTTP`이며 요청 URL에는 `https://`를 사용한다. |

### 4-1. 사설 DNS 서버 설치와 레코드 확인

`aiagent` root 셸에서 진행한다. 아래는 **신규** 구성 명령이다. 이미 운영 중인 VM에서는 `systemctl cat iceberg-dns iceberg-dns-clients`와 `cat /etc/iceberg-private-dns/dnsmasq.conf`로 설정을 확인한 후 아래 `dig` 검증으로 이동한다. 이 VM의 DNS 데몬은 `dnsmasq`다.

```bash
dnf --disablerepo='*' install /srv/offline/rpms/dns/*.rpm
ss -lntup '( sport = :53 )'
install -d -m 0755 /etc/iceberg-private-dns
```

사설 IP의 53번 포트가 사용 가능하면 DNS 레코드를 작성한다. `no-resolv`와 `local=/#/`로 외부 포워딩을 차단한다.

```bash
cat > "/etc/iceberg-private-dns/dnsmasq.conf" <<EOF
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
/usr/sbin/dnsmasq --test --conf-file="/etc/iceberg-private-dns/dnsmasq.conf"
```

프로젝트 전용 nftables 테이블에서 세 VM만 허용한다. `nft list tables`로 같은 이름의 기존 테이블이 다른 서비스에 속하지 않는지 확인하고 신규 구성에서 적용한다. OS 방화벽과 VM 네트워크 규칙에도 [통신 표](../README.md#topology)의 출발지·포트가 열려 있어야 한다.

```bash
nft list tables
cat > "/etc/iceberg-private-dns/clients.nft" <<EOF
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
nft -c -f "/etc/iceberg-private-dns/clients.nft"
```

DNS 기동 전에 접근 규칙이 적용되도록 두 유닛을 등록한다.

```bash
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
systemctl enable --now iceberg-dns
systemctl is-active iceberg-dns-clients iceberg-dns
```

```bash
dig @10.0.123.24 +tcp +short polaris-443.native-iceberg.test A
dig @10.0.123.24 +tcp +short iceberg-native-poc.s3.amazonaws.com A
dig @10.0.123.24 +tcp +short iceberg-native-poc.s3.us-east-1.amazonaws.com A
```

기대 출력은 차례로 `10.0.123.24`, `10.0.163.202`, `10.0.163.202`다.

### 4-2. DB·MinIO 리졸버와 Polaris 전용 리졸버 구성

`db-26-2`와 `ai-platform`에서 각각 root 셸을 연다. 먼저 위의 세 `dig +tcp` 명령을 실행해 응답을 확인한다. 이 폐쇄망 DNS는 로컬 레코드만 응답하므로 VM에서 사용하는 다른 내부 서비스명이 있으면 전환 전에 등록한다. 아래는 검증 VM의 사설 NIC `enp0s5`와 NetworkManager 기준이다.

```bash
nmcli -f DEVICE,STATE,CONNECTION device
nmcli -g GENERAL.CON-UUID device show enp0s5
cat /etc/resolv.conf
NetworkManager --print-config | grep -E 'dns=|rc-manager='
```

`dns=none`으로 리졸버 관리를 꺼 둔 **전용 실습 이미지에서만** 다음을 적용한다. NetworkManager가 이미 `resolv.conf`를 관리하면 다음 블록은 건너뛴다.

```bash
install -d /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/99-iceberg-dns.conf <<'CONF'
[main]
dns=default
rc-manager=file
CONF
nmcli general reload conf
```

`db-26-2`와 `ai-platform`의 활성 프로필에 사설 DNS를 영구 설정한다. `use-vc`는 glibc가 TCP 53으로 질의하도록 한다.

```bash
uuid=$(nmcli -g GENERAL.CON-UUID device show enp0s5)
nmcli connection modify "$uuid" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes \
    ipv4.dns 10.0.123.24 ipv4.dns-options 'use-vc,timeout:2,attempts:1'
nmcli device reapply enp0s5
nmcli general reload dns-rc
cat /etc/resolv.conf
getent ahostsv4 iceberg-native-poc.s3.us-east-1.amazonaws.com
```

`resolv.conf`에서 유일한 nameserver가 `10.0.123.24`이고 options에 `use-vc`가 있는지 확인한다. `aiagent`에서는 [2-1](../README.md#polaris)에서 만든 `/etc/polaris/private-resolv.conf`가 systemd의 `BindReadOnlyPaths`를 통해 JVM에 적용된다.

<a id="transport"></a>

### 4-3. HTTPS 기동 및 DB에서 실제 연결 검증

MinIO 인증서와 키가 준비된 `ai-platform` root 셸에서 시작한다.

```bash
test -s /etc/minio/certs/public.crt && test -s /etc/minio/certs/private.key && systemctl enable --now minio-native
systemctl is-active minio-native
curl --noproxy '*' --fail --cacert /home/opc/native-iceberg-poc/certs/native-poc-ca.crt -sS -o /dev/null -w '%{http_code}\n' https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com/minio/health/ready
```

`200`을 확인한 뒤 `aiagent` root 셸에서 Polaris를 시작한다. JVM 준비 후 인증 전 REST 요청에서 `401`이 나오는지 확인한다.

```bash
systemctl enable --now polaris-native
systemctl is-active polaris-native
pid=$(systemctl show polaris-native -p MainPID --value)
nsenter -t "$pid" -m -r -- cat /etc/resolv.conf
nsenter -t "$pid" -m -r -- getent ahostsv4 ai-platform.subnet0lab23ai.labswoko.oraclevcn.com
nsenter -t "$pid" -m -r -- curl --noproxy '*' --cacert /etc/polaris/certs/ca.crt -sS -o /dev/null -w '%{http_code}\n' https://polaris-443.native-iceberg.test/api/catalog/v1/config
```

`db-26-2`의 `oracle` 셸에서는 네 이름 모두 사설 DNS 응답, OS 해석, TLS 인증서 이름이 일치해야 한다. 아래 점검은 하나라도 틀리면 해당 이름에서 멈춘다.

```bash
(
set -euo pipefail
for name in "polaris-443.native-iceberg.test" "ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" "iceberg-native-poc.s3.amazonaws.com" "iceberg-native-poc.s3.us-east-1.amazonaws.com"; do
    target=10.0.163.202
    [[ $name != "polaris-443.native-iceberg.test" ]] || target=10.0.123.24
    # DNS 서버의 A 레코드와 이 호스트의 실제 이름 해석 결과가 모두 예상 사설 IP여야 한다.
    dns=$(dig @"10.0.123.24" +tcp +time=2 +tries=1 +short A "$name" | sort -u)
    os=$(getent ahostsv4 "$name" | awk '{print $1}' | sort -u)
    printf '%-52s DNS=%s OS=%s expected=%s\n' "$name" "$dns" "$os" "$target"
    [[ $dns == "$target" && $os == "$target" ]] || { echo 'DNS mismatch' >&2; exit 1; }
    if awk -v n="$name" '{sub(/#.*/,""); for(i=2;i<=NF;i++) if(tolower($i)==tolower(n)) found=1} END{exit !found}' /etc/hosts; then
        echo "$name has a static /etc/hosts mapping" >&2; exit 1
    fi
    # Oracle이 보내는 호스트명을 SNI로 전달하고, 그 이름과 내부 CA의 서명 체인을 함께 검사한다.
    timeout 8 openssl s_client -connect "$name:443" -servername "$name" -verify_hostname "$name" \
        -verify_return_error -CAfile "/home/oracle/native-iceberg-poc/certs/native-poc-ca.crt" </dev/null >/dev/null
done
echo 'DNS 및 TLS 검증 성공'
)
```

신규 구축은 이제 [1-2에서 MinIO 키와 버킷을 준비](../README.md#storage-keys)하고 [1-4에서 Iceberg를 커밋](../README.md#seed)한 뒤 [2-2에서 Oracle용 카탈로그 키를 발급](../README.md#polaris-client-secret)한다.

<a id="troubleshooting"></a>

### 어느 단계에서 실패했는지 확인하기

DNS 요청을 확인하려면 Polaris VM의 별도 터미널에서 다음 명령을 실행한 후 DB서버 VM에서 5-6의 조회를 반복한다. 확인이 끝나면 `Ctrl+C`로 캡처를 종료한다.

```bash
sudo tcpdump -n -i any "host 10.0.19.2 and tcp port 53"
```

| 증상 | 다음 확인 |
| --- | --- |
| `dig +tcp` 시간 초과 | DB → DNS TCP 53, 사설 경로, dnsmasq listen-address |
| `dig`는 사설 IP, `getent`는 다른 IP | 활성 리졸버, DHCP DNS, hosts 우선순위, 중복 A 레코드 |
| 글로벌 이름은 성공하고 리전 이름은 실패 | 리전 A 레코드·인증서 SAN·MinIO 도메인·Oracle 443 ACE를 같은 이름으로 대조 |
| DNS·TLS 성공, MinIO가 403과 요청 ID 반환 | MinIO에 도달했다. SigV4 리전, 읽기 키, 버킷·객체 정책을 점검 |
| DNS 설정이 맞는데 Oracle만 `ORA-24247` | 루트와 대상 PDB의 ACL, 패키지 소유자와 실제 로그인 사용자를 확인 |
| 카탈로그 목록은 보이지만 파일 조회 실패 | [현재 스냅샷 조회](../README.md#snapshot)에서 반환한 리전 URL로 `DBMS_CLOUD.GET_OBJECT`를 확인하고 같은 시각의 MinIO 요청 호스트·상태 코드와 대조 |
| 외부 테이블 생성에서 `ORA-06564` | [객체와 뷰](../README.md#views)의 로그 디렉터리와 권한 확인. 기본 디렉터리를 참조하는 방식은 [DATA_PUMP_DIR 설정](../README.md#datapump) 확인 |
