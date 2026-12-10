# 사설 DNS 구성과 S3 버킷 이름 검증

사설 DNS는 Polaris VM `aiagent`(`10.0.123.24`)에서 실행한다. DB서버 VM `db-26-2`가 질의하는 두 버킷 이름은 모두 Object storage VM `ai-platform`(`10.0.163.202`)을 가리킨다. 서비스 배치와 연결 방향은 [구조도](../README.md#topology)에서 확인한다.

## Oracle이 MinIO에서 파일 하나를 읽는 경로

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

## 1. DNS 서비스 설치와 A 레코드 등록

Polaris VM `aiagent`(Oracle Linux 8)에 오프라인 RPM으로 `dnsmasq`, `bind-utils`, `nftables`를 설치한다. 구축 스크립트는 DNS 사설 주소의 53번 포트에 프로젝트 호스트들만 질의할 수 있게 nftables 규칙을 설치한다. Polaris VM에서는 Oracle Linux 8용 RPM의 공식 SHA-256과 RPM 서명을 확인한 뒤 오프라인으로 설치했다. `named`를 운영하는 조직에서는 같은 표의 이름을 내부 DNS의 정확한 레코드 또는 존으로 등록한다. [Oracle Linux 8 DNS 패키지와 체크섬](https://linux.oracle.com/errata/ELBA-2026-65916-0.html)

```bash
ip -br -4 addr
sudo ss -lntup '( sport = :53 )'
sudo bash scripts/dns.sh
sudo systemctl is-active iceberg-dns
sudo cat /etc/iceberg-private-dns/dnsmasq.conf
sudo nft list table inet iceberg_private_dns
for h in "polaris-443.native-iceberg.test" "ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" "iceberg-native-poc.s3.amazonaws.com" "iceberg-native-poc.s3.us-east-1.amazonaws.com"; do
    dig @"10.0.123.24" +tcp +noall +answer "$h" A
done
```

Polaris VM의 사설 IP에서 53번 포트가 사용 중이면 기존 리스너가 어느 인터페이스에 바인딩했는지 먼저 확인한다. 생성되는 설정의 핵심은 아래와 같다. `no-resolv`와 `no-hosts`를 사용하고 상위 DNS를 정의하지 않는다. 스크립트는 DB와 DNS 자체의 이름도 등록한다.

```ini
listen-address=10.0.123.24
bind-interfaces
no-resolv
no-hosts
local=/#/
host-record=polaris-443.native-iceberg.test,10.0.123.24
host-record=ai-platform.subnet0lab23ai.labswoko.oraclevcn.com,10.0.163.202
host-record=iceberg-native-poc.s3.amazonaws.com,10.0.163.202
host-record=iceberg-native-poc.s3.us-east-1.amazonaws.com,10.0.163.202
```

## 2. 운영체제와 Polaris 서비스의 DNS 리졸버 구성

`db-26-2`와 `ai-platform`은 운영체제의 기본 리졸버를 `10.0.123.24`로 지정한다. `aiagent`에서는 Polaris JVM과 카탈로그 복구 유닛이 서비스 전용 `resolv.conf`로 같은 DNS를 사용한다. 작성기에도 JVM의 마운트 네임스페이스를 사용한다. [예제 데이터 작성 명령](../README.md#seed)

DB서버 VM과 Object storage VM에서 다음을 실행한다. MinIO 서버의 관리 도구는 로컬 서비스의 인증서 이름을 사용한다. 다른 업무용 내부 이름도 필요한 환경에서는 전환 전에 사설 DNS에 그 이름을 준비한다.

```bash
nmcli -t -f DEVICE,CONNECTION device
# DB·MinIO VM의 사설 NIC는 enp0s5다.
dig @"10.0.123.24" +tcp +short "iceberg-native-poc.s3.us-east-1.amazonaws.com" A
sudo bash scripts/resolver.sh enp0s5
cat /etc/resolv.conf
getent ahostsv4 "polaris-443.native-iceberg.test"
```

리졸버 설정 후 **DB서버 VM**에서 두 이름을 각각 확인한다. `dig`는 지정한 사설 DNS의 응답을, `getent`는 DB 호스트가 사용하는 기본 이름 해석 결과를 보여 준다.

```bash
for host in "iceberg-native-poc.s3.amazonaws.com" "iceberg-native-poc.s3.us-east-1.amazonaws.com"; do
    dns_ip=$(dig @"10.0.123.24" +tcp +short "$host" A | sort -u)
    os_ip=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u)
    printf '%s  DNS=%s  OS=%s\n' "$host" "$dns_ip" "$os_ip"
done
```

검증 환경의 기대 출력은 다음과 같다. 두 줄 모두 DNS와 OS의 값이 `10.0.163.202`와 같아야 한다.

```text
iceberg-native-poc.s3.amazonaws.com  DNS=10.0.163.202  OS=10.0.163.202
iceberg-native-poc.s3.us-east-1.amazonaws.com  DNS=10.0.163.202  OS=10.0.163.202
```

DB의 유효 설정 예시는 다음과 같다.

```conf
nameserver 10.0.123.24
options use-vc timeout:2 attempts:1
```

`use-vc`는 이 실습의 glibc 조회를 TCP 53으로 보낸다. 일반 UDP 클라이언트를 지원하려면 해당 출발지에서 UDP 53도 허용하고 `dig @"10.0.123.24" "iceberg-native-poc.s3.us-east-1.amazonaws.com" A`로 검증한다. DNS 포워더·OCI DNS·공용 리졸버는 이 데이터 경로에 필요하지 않다.

`dig @서버`만 성공하면 운영체제의 기본 리졸버는 아직 검증되지 않은 것이다. `nmcli device show`, `NetworkManager --print-config`, `readlink -f /etc/resolv.conf`로 관리 주체를 확인한다. `dns=none`으로 설정된 **전용 실습 이미지**에서는 다음 설정을 넣고 NetworkManager 구성을 다시 읽은 뒤 같은 resolver 스크립트를 반복한다. systemd-resolved를 쓰는 기존 인프라는 해당 관리 방식에서 같은 정책을 설정한다.

```ini
# /etc/NetworkManager/conf.d/99-iceberg-dns.conf
[main]
dns=default
rc-manager=file
```

```bash
sudo nmcli general reload conf
sudo bash scripts/resolver.sh enp0s5
```

## 3. DNS 응답과 HTTPS 인증서 검증

MinIO와 Polaris를 기동한 뒤 DB서버 VM `db-26-2`에서 실행한다.

```bash
bash scripts/check-dns-tls.sh
```

이 스크립트는 네 이름 모두에 대해 DNS 서버의 TCP 응답, OS 조회 결과, 예시 설정의 기대 IP를 비교하고 같은 이름의 `/etc/hosts` 항목도 확인한다. 이어 서버마다 CA 체인과 TLS 이름을 확인한다. Polaris VM의 별도 터미널에서 아래 명령을 실행하고 DB서버 VM에서 SQL을 조회하면 DB발 DNS 요청을 확인할 수 있다. 캡처는 `Ctrl+C`로 종료한다.

```bash
sudo tcpdump -n -i any "host 10.0.19.2 and tcp port 53"
```

## 4. 증상별 확인 순서

| 증상 | 다음 확인 |
| --- | --- |
| `dig +tcp` 시간 초과 | DB → DNS TCP 53, 사설 경로, dnsmasq listen-address |
| `dig`는 사설 IP, `getent`는 다른 IP | 활성 리졸버, DHCP DNS, hosts 우선순위, 중복 A 레코드 |
| 글로벌 이름은 성공하고 리전 이름은 실패 | 리전 A 레코드·인증서 SAN·MinIO 도메인·Oracle 443 ACE를 같은 이름으로 대조 |
| DNS·TLS 성공, MinIO가 403과 요청 ID 반환 | MinIO에 도달했다. SigV4 리전, 읽기 키, 버킷·객체 정책을 점검 |
| DNS 설정이 맞는데 Oracle만 `ORA-24247` | 루트와 대상 PDB의 ACL, 패키지 소유자와 실제 로그인 사용자를 확인 |

실제 MinIO는 DB서버 VM의 리전 버킷 호스트명으로 수신한 Parquet GET에 HTTP 200을 반환했다. 같은 시각 Polaris VM에서 내부 MinIO 이름으로 읽은 메타데이터 GET은 HTTP 206이었다. [검증 기록](verification.md#current)
