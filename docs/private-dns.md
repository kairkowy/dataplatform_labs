# 사설 DNS를 먼저 검증하기

Polaris VM은 같은 사설 IP에서 DNS(53)와 Polaris(443)를 제공한다. Oracle이 만든 HTTPS URL의 **호스트명은 그대로 두고 DNS의 A 응답만 MinIO 사설 IP로 바꾼다.** 예를 들어 `https://iceberg-lab.s3.us-east-1.amazonaws.com/iceberg/.../data/file.parquet`에서 DNS가 처리하는 부분은 `iceberg-lab.s3.us-east-1.amazonaws.com`이다. 객체 경로, TLS SNI, HTTP Host, SigV4 서명 대상은 원래 요청을 따른다. DNS 서버는 파일 트래픽을 중계하지 않는다.

| DB 또는 Polaris가 질의할 A 이름 | 응답 예시 | 쓰임 |
| --- | --- | --- |
| `polaris.lake.test` | `10.20.0.53` | Oracle의 OAuth 및 Iceberg REST 카탈로그 |
| `minio.lake.test` | `10.20.0.20` | Polaris의 내부 S3 엔드포인트와 작성기 |
| `iceberg-lab.s3.amazonaws.com` | `10.20.0.20` | Oracle의 버킷 탐색 |
| `iceberg-lab.s3.us-east-1.amazonaws.com` | `10.20.0.20` | Oracle의 메타데이터·manifest·Parquet 읽기 |

### 1. DNS 서버에 레코드 설치

Polaris VM(Oracle Linux 8)에 오프라인 RPM으로 `dnsmasq`, `bind-utils`, `nftables`를 설치한다. 구축 스크립트는 DNS 사설 주소의 53번 포트에 프로젝트 호스트들만 질의할 수 있게 nftables 규칙을 설치한다. Polaris VM에서는 Oracle Linux 8용 RPM의 공식 SHA-256과 RPM 서명을 확인한 뒤 오프라인으로 설치했다. `named`를 운영하는 조직에서는 같은 표의 이름을 내부 DNS의 정확한 레코드 또는 존으로 등록한다. [Oracle Linux 8 DNS 패키지와 체크섬](https://linux.oracle.com/errata/ELBA-2026-65916-0.html)

```bash
source scripts/common.sh
ip -br -4 addr
sudo ss -lntup '( sport = :53 )'
sudo bash scripts/dns.sh
sudo systemctl is-active iceberg-dns
sudo cat /etc/iceberg-private-dns/dnsmasq.conf
sudo nft list table inet iceberg_private_dns
for h in "$POLARIS_HOST" "$MINIO_HOST" "$GLOBAL_HOST" "$REGIONAL_HOST"; do
    dig @"$DNS_IP" +tcp +noall +answer "$h" A
done
```

Polaris VM의 사설 IP에서 53번 포트가 사용 중이면 기존 리스너가 어느 인터페이스에 바인딩했는지 먼저 확인한다. 생성되는 설정의 핵심은 아래와 같다. `no-resolv`와 `no-hosts`를 사용하고 상위 DNS를 정의하지 않는다. 스크립트는 DB와 DNS 자체의 이름도 등록한다.

```ini
listen-address=10.20.0.53
bind-interfaces
no-resolv
no-hosts
local=/#/
host-record=polaris.lake.test,10.20.0.53
host-record=minio.lake.test,10.20.0.20
host-record=iceberg-lab.s3.amazonaws.com,10.20.0.20
host-record=iceberg-lab.s3.us-east-1.amazonaws.com,10.20.0.20
```

### 2. DB서버 VM·Object storage VM의 기본 리졸버와 Polaris VM의 서비스 리졸버

DB서버 VM과 Object storage VM은 아래 명령으로 기본 리졸버를 지정한다. Polaris VM의 Polaris JVM과 복구 유닛은 서비스 전용 resolv.conf로 같은 사설 DNS를 사용한다. 작성기에도 JVM의 마운트 네임스페이스를 사용한다. [예제 데이터 작성 명령](../README.md#seed)

DB서버 VM과 Object storage VM에서 다음을 실행한다. MinIO 서버의 관리 도구는 로컬 서비스의 인증서 이름을 사용한다. 다른 업무용 내부 이름도 필요한 환경에서는 전환 전에 사설 DNS에 그 이름을 준비한다.

```bash
source scripts/common.sh
nmcli -t -f DEVICE,CONNECTION device
# 바로 위에서 확인한 NIC로 바꾼다.
NIC=enp0s5
dig @"$DNS_IP" +tcp +short "$REGIONAL_HOST" A
sudo bash scripts/resolver.sh "$NIC"
cat /etc/resolv.conf
getent ahostsv4 "$POLARIS_HOST"
getent ahostsv4 "$REGIONAL_HOST"
```

DB의 유효 설정 예시는 다음과 같다.

```conf
nameserver 10.20.0.53
options use-vc timeout:2 attempts:1
```

`use-vc`는 이 실습의 glibc 조회를 TCP 53으로 보낸다. 일반 UDP 클라이언트를 지원하려면 해당 출발지에서 UDP 53도 허용하고 `dig @"$DNS_IP" "$REGIONAL_HOST" A`로 검증한다. DNS 포워더·OCI DNS·공용 리졸버는 이 데이터 경로에 필요하지 않다.

`dig @서버`만 성공하면 운영체제의 기본 리졸버는 아직 검증되지 않은 것이다. `nmcli device show`, `NetworkManager --print-config`, `readlink -f /etc/resolv.conf`로 관리 주체를 확인한다. `dns=none`으로 설정된 **전용 실습 이미지**에서는 다음 설정을 넣고 NetworkManager 구성을 다시 읽은 뒤 같은 resolver 스크립트를 반복한다. systemd-resolved를 쓰는 기존 인프라는 해당 관리 방식에서 같은 정책을 설정한다.

```ini
# /etc/NetworkManager/conf.d/99-iceberg-dns.conf
[main]
dns=default
rc-manager=file
```

```bash
sudo nmcli general reload conf
sudo bash scripts/resolver.sh "$NIC"
```

### 3. 서비스 시작 후 DB서버 VM에서 입증

```bash
bash scripts/check-dns-tls.sh
```

이 스크립트는 네 이름 모두에 대해 DNS 서버의 TCP 응답, OS 조회 결과, 예시 설정의 기대 IP를 비교하고 같은 이름의 `/etc/hosts` 항목도 확인한다. 이어 서버마다 CA 체인과 TLS 이름을 확인한다. Oracle SQL 실행 시 DNS 서버에서는 다음과 같이 DB발 요청을 관측할 수 있다.

```bash
source scripts/common.sh
sudo tcpdump -n -i any "host $DB_IP and tcp port 53"
```

| 증상 | 다음 확인 |
| --- | --- |
| `dig +tcp` 시간 초과 | DB → DNS TCP 53, 사설 경로, dnsmasq listen-address |
| `dig`는 사설 IP, `getent`는 다른 IP | 활성 리졸버, DHCP DNS, hosts 우선순위, 중복 A 레코드 |
| 글로벌 이름은 성공하고 리전 이름은 실패 | 리전 A 레코드·인증서 SAN·MinIO 도메인·Oracle 443 ACE를 같은 이름으로 대조 |
| DNS·TLS 성공, MinIO가 403과 요청 ID 반환 | MinIO에 도달했다. SigV4 리전, 읽기 키, 버킷·객체 정책을 점검 |
| DNS 설정이 맞는데 Oracle만 `ORA-24247` | 루트와 대상 PDB의 ACL, 패키지 소유자와 실제 로그인 사용자를 확인 |
