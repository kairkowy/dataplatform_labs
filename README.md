이 문서는 Oracle 26ai의 DBMS_CATALOG, DBMS_CLOUD 기능을 이용하여 Iceberg catalog와 Object Staoage의 파일을 연결하는 파이프라인 구성에 필요한 예제를 다룹니다

# 폐쇄망 Oracle 26ai와 MinIO Iceberg 구축 가이드

Oracle에서 현재 Iceberg 스냅샷을 조회하고, Iceberg 테이블과 개별 Parquet 파일을 각각 Oracle 뷰로 읽는 실습이다. DB서버 VM은 Polaris에서 카탈로그를 조회하고 Object storage VM의 MinIO에서 파일을 읽는다. **사설 DNS는 Oracle이 사용하는 두 S3 버킷 이름을 MinIO의 사설 IP로 해석한다.** [한 파일의 실제 요청 경로](#dns)

## 목적별 읽는 순서

| 목적 | 읽는 순서 | 확인할 결과 |
| --- | --- | --- |
| 새 환경 구축 | [서버와 포트](#topology) → [0. 오프라인 준비](#prepare) → [1. 사설 DNS 구성](#dns) → [2. TLS](#tls) → [3. 오브젝트 스토리지 서비스 구성](#minio) → [4. Polaris 구성](#polaris) → [5. 예제 데이터](#seed) | 두 버킷 이름이 같은 사설 IP로 해석되고 작성기가 `METADATA`와 `PARQUET_URI`를 출력한다. |
| Oracle 구성 및 조회 | [6. Oracle DB 서버 구성](#oracle) → [7. 카탈로그·파일 조회](#queries) → [8. 결과 확인](#result) | 직접 로그인한 `IBG_POC`에서 두 뷰가 각각 5행·합계 1500을 반환한다. |
| 이미 구축된 VM 운영 | [실제 서비스 시작·중지·재시작](#operations) | VM별 서비스 상태와 재기동 후 조회 결과를 확인한다. |
| 오류 진단 또는 예제 코드 확인 | [증상별 점검](#troubleshooting) · [파일별 코드 위치](#sources) | 실패한 단계의 확인 명령과 사용한 파일을 같은 페이지에서 대조한다. |

역할별로 필요한 절차만 볼 때는 [DNS 구축·진단](docs/private-dns.md)과 [Oracle DBA·IBG_POC 작업](docs/oracle.md)을 사용한다. 실제 배치에서 관측한 DNS·HTTPS·SQL 결과는 [검증 기록](docs/verification.md#current)에 있다.

아래 호스트명·사설 IP·DB 객체명은 검증 환경의 실제 값이다. 각 단계에는 실행 명령과 스크립트 원문이 함께 있다. [즉시 SQL 조회](#live-sql) · [Oracle과 Polaris의 인증](#authentication) 별도 표시가 없으면 명령은 해당 VM의 저장소 루트에서 Bash로 실행한다.

<a id="topology"></a>

## 서버 배치와 필요한 포트

세 VM이 서비스를 실행한다. Polaris VM의 DNS와 카탈로그는 같은 사설 IP에서 서로 다른 포트를 사용한다. 네 번째 VM은 검증 경로 밖의 참조 환경이다.

| 서버 | 실제 서비스 주소 | 설치할 구성 요소 |
| --- | --- | --- |
| DB서버 VM (`db-26-2`) · Oracle DB | `db-26-2.subnet0lab23ai.labswoko.oraclevcn.com / 10.0.19.2` | Oracle AI Database 26ai, SQL*Plus, DBMS_CLOUD, Data Studio의 DBMS_CATALOG·DBMS_SHARE, 아웃바운드 TLS Wallet |
| Polaris VM (`aiagent`) · 사설 DNS | `dns.native-iceberg.test / 10.0.123.24` | dnsmasq와 내부 A 레코드. 외부 포워더 없음 |
| Polaris VM · Polaris | `polaris-443.native-iceberg.test / 10.0.123.24` | Apache Polaris 1.6.0, JDK 21, TLS, 예제 데이터 작성용 Python |
| Object storage VM (`ai-platform`) · MinIO | `ai-platform.subnet0lab23ai.labswoko.oraclevcn.com / 10.0.163.202` | MinIO 서버·mc, 버킷, S3 읽기·쓰기 정책, TLS |

![서비스 VM 3대와 참조 VM 1대. Oracle DB와 Polaris의 사설 DNS 조회, REST와 MinIO S3 요청의 프로토콜·URI](docs/architecture.svg)

| 출발지 | 목적지 | 사전에 허용할 포트 |
| --- | --- | --- |
| DB·Polaris·MinIO 관리 클라이언트 | 사설 DNS | TCP 53. 이 가이드의 glibc는 `use-vc` 사용. UDP를 사용하는 클라이언트에는 UDP 53도 허용 |
| DB | Polaris 사설 IP | TCP 443, OAuth 토큰과 카탈로그 조회 |
| DB | MinIO 사설 IP | TCP 443, 버킷 탐색과 객체 읽기 |
| Polaris VM의 카탈로그 서비스·예제 작성기 | MinIO 사설 IP | TCP 443, 메타데이터와 데이터 읽기·쓰기 |
| SQL 클라이언트 | Oracle PDB 리스너 | DB서버 VM에서 로컬 접속하는 예제. 외부 클라이언트 사용 시 그 출발지에서만 실제 DB 리스너 포트를 허용 |

세 서비스 VM은 각각 기본 NIC와 사설 IP 하나를 사용한다. 각 서버의 OS 방화벽과 네트워크 방화벽에 위 출발지·목적지를 함께 적용한다. 데이터 경로에는 마운트 URI의 기본 HTTPS 포트 443을 사용한다.

<a id="authentication"></a>

## Oracle의 두 HTTPS 인증 경로

> [!IMPORTANT]
> **Oracle → Polaris는 OAuth 2.0 Bearer 토큰**, **Oracle → MinIO는 S3 Signature Version 4(SigV4)**를 사용한다. `IBG_POC`가 마운트한 `MINIO_NATIVE_ONPREM`에서 두 자격 증명은 서로 다른 인수에 연결된다. [Oracle DBMS_CATALOG의 Credential 모델](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_catalog.html)

| 항목 | Oracle → Polaris 카탈로그 | Oracle → MinIO 객체 읽기 |
| --- | --- | --- |
| Oracle 객체 | `IBG_POC.NATIVE_POLARIS_SERVICE_CRED` | `IBG_POC.NATIVE_MINIO_CRED` |
| 마운트 인수 | `catalog_credential` | `data_storage_credential` |
| 생성 API | `DBMS_SHARE.CREATE_BEARER_TOKEN_CREDENTIAL` | `DBMS_CLOUD.CREATE_CREDENTIAL` |
| 요청 인증 | 카탈로그 GET에 `Authorization: Bearer <access_token>` | 저장소 Credential의 access key ID와 secret key로 S3 요청에 SigV4 서명 |
| 목적지 | `polaris-443.native-iceberg.test:443` → `10.0.123.24` | 글로벌·리전 버킷 FQDN → `10.0.163.202:443` |

1. **토큰 발급.** Oracle은 등록한 OAuth 클라이언트 `root`의 자격 증명으로 `POST https://polaris-443.native-iceberg.test/api/catalog/v1/oauth/tokens`를 호출한다. 이 PoC는 `grant_type=client_credentials`, `scope=PRINCIPAL_ROLE:ALL`을 사용한다. `root`는 이 실습의 Polaris principal이다.
2. **카탈로그 조회.** Oracle은 발급된 access token을 Bearer 헤더에 넣고 `GET /api/catalog/v1/native_catalog/namespaces/NATIVE_POC/tables/ACCESS_TEST`를 호출해 현재 메타데이터 위치를 얻는다.
3. **파일 읽기.** Oracle은 `NATIVE_MINIO_CRED`로 서명한 요청을 버킷 호스트명으로 보낸다. 사설 DNS가 그 이름을 MinIO 사설 IP로 해석하며 JSON·Avro·Parquet는 Object storage VM에서 직접 읽는다.

[Credential 생성 코드](#code-credentials) · [마운트 SQL](#code-02-mount)

<a id="live-sql"></a>

## 이미 구성된 DB에서 바로 조회하기

DB서버 VM `db-26-2`에서 실행한다. Oracle이 비밀번호를 묻는다.

```bash
sudo -iu oracle
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
/home/oracle/app/product/oracle/dbhome/bin/sqlplus -L 'IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com'
```

```sql
SHOW USER
SHOW CON_NAME
SELECT id, item_name, quantity, status FROM IBG_POC.V_ACCESS_TEST ORDER BY id;
SELECT COUNT(*) AS rows_read, SUM(quantity) AS quantity FROM IBG_POC.V_ACCESS_FILE;
```

기대값은 `USER=IBG_POC`, `CON_NAME=ORCLPDB2`, 5행·합계 1500이다. 마운트 이름은 `MINIO_NATIVE_ONPREM`이다.

<a id="prepare"></a>

## 0. 오프라인 준비와 공통 값

기준은 Oracle Linux/RHEL 계열, systemd, NetworkManager, IPv4, 빈 실습용 서비스 호스트다. Oracle 엔진과 대상 PDB는 설치되어 있다고 가정한다. 같은 내부 시간원으로 서버 시각을 맞춘다. 인터넷에 연결된 준비 환경에서 배포본의 서명·체크섬을 검증해 내부 반입한다.

| 위치 | 준비할 파일·도구 |
| --- | --- |
| 세 서비스 VM | 이 저장소, Bash, `ip`, OpenSSL, 내부 CA 공개 인증서, DNS 확인용 `bind-utils` |
| DNS | `dnsmasq` RPM과 종속 패키지 |
| MinIO | OS·CPU에 맞는 승인된 `minio`, `mc` 실행 파일, 쓰기 가능한 데이터 볼륨 `/data/minio` |
| Polaris | Apache Polaris 1.6.0 binary tgz, JDK 21, Python 3.11+ 및 전이 의존성까지 받은 wheelhouse. 검증 환경의 `pyiceberg==0.12.0`, `pyarrow==26.0.1`, `requests` |
| DB | 해당 RU의 Oracle Home·SQL*Plus·orapki, Python 및 `oracledb` wheel과 종속 파일 |

Polaris 배포본과 MinIO 도메인 설정은 프로젝트 문서를 기준으로 확인할 수 있다. [Polaris 1.6.0 배포본](https://polaris.apache.org/downloads/1.6.0/) · [MinIO 서버 설정](https://github.com/minio/minio/blob/master/docs/config/README.md)

내부 반입 디렉터리를 역할별로 준비했다면 각 서버에서 아래처럼 RPM을 설치한다. Polaris VM에는 dns와 polaris 묶음을 모두 설치한다. DNS용 묶음에는 dnsmasq·bind-utils·nftables, Polaris용 묶음에는 JDK·Python·bind-utils를 넣는다. 대상 OS 버전·CPU·Python 버전에 맞는 의존성까지 같은 디렉터리에 둔다.

```bash
# Polaris VM
sudo dnf --disablerepo='*' install /srv/offline/rpms/dns/*.rpm /srv/offline/rpms/polaris/*.rpm
# Object storage VM
sudo dnf --disablerepo='*' install /srv/offline/rpms/minio/*.rpm
# DB서버 VM
sudo dnf --disablerepo='*' install /srv/offline/rpms/db/*.rpm
```

세 VM에 저장소를 배치한다. 스크립트에 실측 환경값을 직접 적었고 아래 파일은 그 값을 한곳에 모은 목록이다. 비밀번호와 MinIO 키는 프롬프트에서 입력하거나 서버의 권한 제한 파일에서 읽는다.

<a id="src-env"></a>

<a id="code-lab-env"></a>

### 검증 환경의 서버·서비스 설정값 · `config/lab.env.example`

```bash
# 검증한 환경값을 모은 참고 목록이다. 각 스크립트에는 해당 값이 직접 들어 있다.
DB_IP=10.0.19.2
DNS_IP=10.0.123.24
POLARIS_IP=10.0.123.24
MINIO_IP=10.0.163.202
DB_HOST=db-26-2.subnet0lab23ai.labswoko.oraclevcn.com
DNS_HOST=dns.native-iceberg.test
POLARIS_HOST=polaris-443.native-iceberg.test
MINIO_HOST=ai-platform.subnet0lab23ai.labswoko.oraclevcn.com
BUCKET=iceberg-native-poc
REGION=us-east-1
PDB=ORCLPDB2
DB_SERVICE=orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
DB_PORT=1521
JAVA_HOME=/opt/polaris-java21
WALLET_DIR=/home/oracle/wallets/ssl
DB_LOG_DIR=/home/oracle/iceberg-lab/external-logs
ORACLE_SID=orcl
ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
DB_USER=IBG_POC
POLARIS_VM=aiagent.subnet0lab23ai.labswoko.oraclevcn.com
GLOBAL_HOST=iceberg-native-poc.s3.amazonaws.com
REGIONAL_HOST=iceberg-native-poc.s3.us-east-1.amazonaws.com
DB_CA_FILE=/home/oracle/native-iceberg-poc/certs/native-poc-ca.crt
POLARIS_CA_FILE=/etc/polaris/certs/ca.crt
MINIO_CA_FILE=/home/opc/native-iceberg-poc/certs/native-poc-ca.crt
CATALOG_NAME=MINIO_NATIVE_ONPREM
CATALOG_CREDENTIAL=NATIVE_POLARIS_SERVICE_CRED
STORAGE_CREDENTIAL=NATIVE_MINIO_CRED
```

<a id="code-common"></a>

### 실행 스크립트가 함께 사용하는 환경 설정 · `scripts/common.sh`

```bash
# 각 셸 스크립트가 불러오는 공통 설정이다. 내부 HTTPS 요청은 사설 DNS가 가리키는 서버로 직접 보낸다.
if [[ $- != *i* ]]; then set -euo pipefail; fi
export NO_PROXY="db-26-2.subnet0lab23ai.labswoko.oraclevcn.com,polaris-443.native-iceberg.test,ai-platform.subnet0lab23ai.labswoko.oraclevcn.com,iceberg-native-poc.s3.amazonaws.com,iceberg-native-poc.s3.us-east-1.amazonaws.com,localhost,127.0.0.1${NO_PROXY:+,$NO_PROXY}"
export no_proxy="$NO_PROXY"
die() { echo "$*" >&2; exit 1; }
need_root() { [[ $EUID == 0 ]] || die 'Run with sudo'; }
local_ip() { ip -4 -o address show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$1" || die "This host does not own $1"; }
account() { id "$1" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /sbin/nologin "$1"; }
# 비밀값은 터미널에서 숨겨 입력하고 호출자에게만 전달한다.
secret() {
    local value
    read -rsp "$1: " value </dev/tty
    echo >&2
    [[ $value =~ ^[A-Za-z0-9._~+=/-]{8,}$ ]] || die 'Use 8+ characters from A-Z a-z 0-9 . _ ~ + = / - for this lab secret.'
    printf '%s' "$value"
}

access_id() {
    local value
    read -rsp "$1: " value </dev/tty
    echo >&2
    [[ $value =~ ^[A-Za-z0-9._~+=/-]{3,}$ ]] || die 'Use a MinIO key ID of at least three characters.'
    printf '%s' "$value"
}
```

<a id="dns"></a>

## 1. 사설 DNS 구성

사설 DNS는 Polaris VM `aiagent`(`10.0.123.24`)에서 운영한다. `dnsmasq`가 버킷 이름과 서비스 이름에 대해 내부 A 레코드를 제공한다.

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

### 1-1. DNS 서비스 설치와 A 레코드 등록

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

<a id="src-network"></a>

<a id="code-dns"></a>

#### DNS 설치·레코드·접근 제어·부팅 설정 전체 · `scripts/dns.sh`

```bash
#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
local_ip "10.0.123.24"
# aiagent에서 DNS와 Polaris를 함께 실행한다. 아래 접근 규칙은 DNS 사설 IP의 53번 포트에 적용한다.
command -v nft >/dev/null || die 'Install the nftables RPM from the offline media'
dir=/etc/iceberg-private-dns
if [[ ! -f $dir/clients.nft ]] && nft list table inet iceberg_private_dns >/dev/null 2>&1; then
    die 'An existing nft table uses the project name; check its owner first'
fi
install -d -m 0755 "$dir"
# 외부 DNS로 전달하지 않는다. 글로벌·리전 버킷 이름 모두 MinIO 사설 IP를 반환하며 객체 경로는 그대로 유지된다.
cat > "$dir/dnsmasq.conf" <<EOF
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
/usr/sbin/dnsmasq --test --conf-file="$dir/dnsmasq.conf"
cat > "$dir/clients.nft" <<EOF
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
    if dig @"10.0.123.24" +tcp +tries=1 +time=1 +short "iceberg-native-poc.s3.us-east-1.amazonaws.com" A | grep -Fx "10.0.163.202"; then exit 0; fi
    sleep 1
done
die 'DNS did not return the expected bucket A record'
```

### 1-2. 운영체제와 Polaris 서비스의 DNS 리졸버 구성

`db-26-2`와 `ai-platform`은 운영체제의 기본 리졸버를 `10.0.123.24`로 지정한다. `aiagent`에서는 Polaris JVM과 카탈로그 복구 유닛이 서비스 전용 `resolv.conf`로 같은 DNS를 사용한다. 작성기에도 JVM의 마운트 네임스페이스를 사용한다.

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

<a id="code-resolver"></a>

#### 사설 DNS 리졸버 전환 · `scripts/resolver.sh`

```bash
#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
dev=${1:-enp0s5}
uuid=$(nmcli -g GENERAL.CON-UUID device show "$dev")
[[ -n $uuid && $uuid != -- ]] || die "No active profile for $dev"
# 기본 리졸버를 바꾸기 전에 Polaris와 MinIO의 사설 A 레코드가 TCP 53으로 응답하는지 확인한다.
dig @"10.0.123.24" +tcp +short "polaris-443.native-iceberg.test" A | grep -Fx "10.0.123.24"
dig @"10.0.123.24" +tcp +short "iceberg-native-poc.s3.us-east-1.amazonaws.com" A | grep -Fx "10.0.163.202"
# DHCP의 DNS 대신 사설 DNS를 사용하고 use-vc로 리졸버가 TCP 질의를 보내게 한다.
nmcli connection modify "$uuid" ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes \
    ipv4.dns "10.0.123.24" ipv4.dns-options 'use-vc,timeout:2,attempts:1'
nmcli device reapply "$dev"
nmcli general reload dns-rc
awk -v ns="10.0.123.24" '$1=="nameserver"{n++; if ($2!=ns) bad=1} END{exit !(n==1 && !bad)}' /etc/resolv.conf || die 'Check NetworkManager DNS ownership and other active profiles; see README.'
grep -Eq '^options .*use-vc' /etc/resolv.conf || die 'TCP resolver option is missing'
for host in "iceberg-native-poc.s3.amazonaws.com" "iceberg-native-poc.s3.us-east-1.amazonaws.com" "ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" "polaris-443.native-iceberg.test"; do
    expected=10.0.163.202
    [[ $host != "polaris-443.native-iceberg.test" ]] || expected=10.0.123.24
    actual=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u)
    [[ $actual == "$expected" ]] || die "$host resolved to $actual instead of $expected"
    printf '%s -> %s\n' "$host" "$actual"
done
```

<a id="tls"></a>

## 2. MinIO와 Polaris의 TLS 인증서 구성

Object storage VM `ai-platform`에서 MinIO용 개인 키와 인증서 서명 요청(CSR)을 생성한다. Polaris VM `aiagent`에서는 같은 스크립트로 Polaris용 키와 CSR을 생성한다.

```bash
# Object storage VM
sudo bash scripts/tls-csr.sh minio
# Polaris VM
sudo bash scripts/tls-csr.sh polaris
```

| VM | CA에 제출할 CSR | 발급 후 서버 인증서 | 내부 CA 공개 인증서 |
| --- | --- | --- | --- |
| Object storage VM | `/etc/minio/certs/server.csr` | `/etc/minio/certs/public.crt` | `/home/opc/native-iceberg-poc/certs/native-poc-ca.crt` |
| Polaris VM | `/etc/polaris/certs/server.csr` | `/etc/polaris/certs/native443.crt` | `/etc/polaris/certs/ca.crt` |
| DB서버 VM | Oracle Wallet에 CA 등록 | Wallet `/home/oracle/wallets/ssl` | `/home/oracle/native-iceberg-poc/certs/native-poc-ca.crt` |

신규 구축 시 내부 CA가 CSR의 DNS SAN을 포함해 서버 인증용으로 서명한다. 위 경로에 공개 CA를 설치한다. Polaris VM의 작성기는 OS 계정 `polaris`에서 `/etc/polaris/certs/ca.crt`를 직접 사용한다. 검증 VM의 기존 JVM은 `/etc/polaris/certs/truststore.p12`를 사용한다.

```bash
# Polaris VM에서 OS 신뢰 저장소에도 공개 CA 등록
sudo install -m 0644 /etc/polaris/certs/ca.crt /etc/pki/ca-trust/source/anchors/native-iceberg-ca.crt
sudo update-ca-trust
# 신규 JVM이 기본 Java 신뢰 저장소를 사용할 때
sudo /opt/polaris-java21/bin/keytool -importcert -cacerts -alias native-iceberg-ca -file /etc/polaris/certs/ca.crt
```

<a id="code-tls-csr"></a>

### 각 서비스의 인증서 요청과 SAN 생성 · `scripts/tls-csr.sh`

```bash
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
```

<a id="minio"></a>

## 3. 오브젝트 스토리지 서비스 구성 (MinIO)

MinIO와 실습 버킷은 Object storage VM `ai-platform`(`10.0.163.202`)에 구성한다. 오프라인 반입 경로는 `/srv/offline`이다. 볼륨을 별도로 쓰면 먼저 `/data/minio`에 마운트한다.

```bash
sudo install -m 0755 /srv/offline/minio /usr/local/bin/minio
sudo install -m 0755 /srv/offline/mc /usr/local/bin/mc
sudo bash scripts/services.sh minio
sudo curl --fail --cacert /home/opc/native-iceberg-poc/certs/native-poc-ca.crt https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com/minio/health/ready
sudo bash scripts/storage.sh
```

`services.sh`는 MinIO를 사설 IP의 443에 바인딩하고 `MINIO_DOMAIN=s3.amazonaws.com,s3.us-east-1.amazonaws.com`과 `MINIO_SITE_REGION=us-east-1`을 설정한다. `storage.sh`는 `iceberg-native-poc` 버킷을 만들고 다음 계정을 구성한다.

| 계정 | 다음에 입력할 곳 | 범위 |
| --- | --- | --- |
| MinIO 관리자 키 (비공개 입력) | MinIO 초기 구성 | MinIO 관리자 |
| MinIO 쓰기 키 (비공개 입력) | Polaris 서비스·5행 작성기 | 해당 버킷 탐색과 `iceberg/` 아래 읽기·쓰기 |
| MinIO 읽기 키 (비공개 입력) | Oracle `NATIVE_MINIO_CRED` | 버킷 리전·목록 확인과 `iceberg/` 객체 읽기 |

<a id="s3-region"></a>

### 고객 환경의 S3 리전명

MinIO의 `MINIO_SITE_REGION`에는 `seoul-dc1` 같은 고객 정의 리전명을 지정할 수 있다. 이 Oracle 26ai–Polaris–MinIO 구성에서 SQL 조회까지 검증한 값은 **`us-east-1`**이며, 고객 정의 리전명으로 Oracle 조회가 성공하는지는 미검증이다. [MinIO 리전 설정](https://github.com/minio/minio/blob/master/docs/config/README.md)

<a id="src-services"></a>

<a id="shared-service-script"></a>

<a id="code-services"></a>

### MinIO·Polaris 서비스 설치 및 systemd 구성 · `scripts/services.sh`

```bash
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
```

<a id="code-storage"></a>

### 버킷·계정·S3 정책 생성 · `scripts/storage.sh`

```bash
#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
local_ip "10.0.163.202"
export MC_CONFIG_DIR=/root/.mc-iceberg-lab
install -d -m 0700 "$MC_CONFIG_DIR/certs/CAs"
install -m 0644 "/home/opc/native-iceberg-poc/certs/native-poc-ca.crt" "$MC_CONFIG_DIR/certs/CAs/lab.pem"
# mc는 내부 CA와 MinIO의 TLS 호스트명을 사용한다. 관리자 키는 권한이 제한된 로컬 파일에서 읽는다.
source /etc/minio/minio.env
umask 077
printf '%s\n%s\n' "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" |
    mc alias set native-poc "https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" --api S3v4 --path on >/dev/null
mc mb --ignore-existing --region "us-east-1" "native-poc/iceberg-native-poc"
work=$(mktemp -d)
trap 'rm -f "$work/reader.json" "$work/writer.json"; rmdir "$work"' EXIT
# Oracle 조회에는 읽기 정책을, 예제 데이터 작성에는 iceberg/ 아래의 쓰기도 허용하는 정책을 연결한다.
for role in reader writer; do
    actions='"s3:GetObject"'
    if [[ $role == writer ]]; then
        actions+=',"s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"'
    fi
    cat > "$work/$role.json" <<EOF
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetBucketLocation","s3:ListBucket"],"Resource":["arn:aws:s3:::iceberg-native-poc"]},
 {"Effect":"Allow","Action":[$actions],"Resource":["arn:aws:s3:::iceberg-native-poc/iceberg/*"]}
]}
EOF
    mc admin policy create native-poc "iceberg-$role" "$work/$role.json"
    user_id=$(access_id "MinIO $role access key ID")
    if ! mc admin user info native-poc "$user_id" >/dev/null 2>&1; then
        pw=$(secret "MinIO $role secret key")
        printf '%s\n%s\n' "$user_id" "$pw" | mc admin user add native-poc >/dev/null
        unset pw
    fi
    mc admin policy attach native-poc "iceberg-$role" --user "$user_id"
done
```

<a id="polaris"></a>

## 4. Polaris 구성

Apache Polaris 카탈로그 서비스는 Polaris VM `aiagent`(`10.0.123.24`)에 구성한다. 3단계의 [공통 서비스 설치 스크립트](#code-services)를 `polaris` 인수로 실행한다.

Oracle Linux 8(x86_64)이 설치된 Polaris VM에서 Java 21로 Polaris 1.6.0을 실행했다. CA 등록 도구인 keytool을 포함하는 JDK 또는 런타임을 `/opt/polaris-java21`에 설치한다. tgz의 최상위 디렉터리를 확인한 뒤 **`/opt/polaris/bin/server`가 실행 가능한 위치**에 배포본 전체를 푼다. 아래는 최상위 디렉터리가 하나인 배포본 예다.

```bash
tar -tf /srv/offline/polaris-bin.tgz | head
sudo install -d /opt/polaris
sudo tar -xf /srv/offline/polaris-bin.tgz --strip-components=1 -C /opt/polaris
test -x /opt/polaris/bin/server
sudo bash scripts/services.sh polaris
pid=$(systemctl show polaris-native -p MainPID --value)
sudo nsenter -t "$pid" -m -r -- getent ahostsv4 "ai-platform.subnet0lab23ai.labswoko.oraclevcn.com"
sudo nsenter -t "$pid" -m -r -- curl --cacert /etc/polaris/certs/ca.crt -sS -o /dev/null -w '%{http_code}\n' "https://polaris-443.native-iceberg.test/api/catalog/v1/config"
```

JVM 기동 후 인증 전 요청에 401이 오면 DNS·TLS와 REST 리스너를 통과한 것이다. 이때 입력하는 **Polaris `root` OAuth client secret**과 MinIO 관리자 암호는 별개다. 스크립트는 서비스에 Java 21, Polaris VM 사설 IP의 HTTPS 443, 서버 인증서, realm `POLARIS`, MinIO 작성기 키를 설정한다.

이 실습은 단일 노드 MinIO와 Polaris의 `in-memory` 메타스토어를 사용한다. **Polaris가 재시작하면 카탈로그 등록이 사라진다.** 데이터가 남은 창고에서 시드 스크립트를 다시 실행하기 전에 권위 있는 기존 metadata URI로 테이블을 재등록한다. 아래 실습은 새 창고용이다. 운영 배포에서는 영속 메타스토어, 백업, 읽기 전용 Polaris principal을 준비한다. [Apache Polaris](https://polaris.apache.org/releases/1.6.0/) · [JDBC 메타스토어 예제](https://polaris.apache.org/guides/jdbc/)

<a id="transport"></a>

### 4-1. 두 HTTPS 서비스의 DNS와 인증서 검증

DB서버 VM `db-26-2`에서 실행한다. 이 시점에는 2단계의 인증서와 3·4단계의 HTTPS 서비스가 모두 준비되어 있어야 한다.

```bash
bash scripts/check-dns-tls.sh
```

이 스크립트는 네 이름 모두에 대해 DNS 서버의 TCP 응답, OS 조회 결과, 예시 설정의 기대 IP를 비교하고 같은 이름의 `/etc/hosts` 항목도 확인한다. 이어 서버마다 CA 체인과 TLS 이름을 확인한다.

<a id="code-check-dns-tls"></a>

#### DNS 응답과 인증서 이름을 대조하는 스크립트 · `scripts/check-dns-tls.sh`

```bash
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
```

<a id="seed"></a>

## 5. Iceberg 데이터 5행 생성

Polaris VM `aiagent`에서 OS 계정 `polaris`가 읽을 수 있는 저장소 디렉터리에 들어가 작성기를 실행한다. 예제는 REST 관리 API로 `native_catalog`를 구성하고 PyIceberg로 `NATIVE_POC.ACCESS_TEST` 테이블을 만든다. REST용 Bearer와 스토리지용 S3 자격 증명은 별도로 전달한다. `endpointInternal=https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com`를 설정하며 Oracle에 공개할 별도 S3 endpoint는 생략한다.

```bash
pid=$(systemctl show polaris-native -p MainPID --value)
repo=$PWD
sudo nsenter -t "$pid" -m -r --wd="$repo" -- sudo -u polaris env HOME=/var/lib/polaris bash
# 새 셸에서 다음을 실행한다.
python3.11 -m venv ~/.venvs/iceberg-writer
source ~/.venvs/iceberg-writer/bin/activate
python -m pip install --no-index --find-links=/srv/offline/wheels 'pyiceberg[pyarrow]==0.12.0' 'pyarrow==26.0.1' requests
export AWS_CA_BUNDLE=/etc/polaris/certs/ca.crt SSL_CERT_FILE=/etc/polaris/certs/ca.crt
python scripts/seed.py
```

성공하면 `SNAPSHOT`, `METADATA`, `PARQUET_URI`가 출력된다. **`PARQUET_URI`는 Oracle 실습에, `METADATA`의 S3 URI는 고정 데이터셋 복구에 사용하므로 보관한다.** 같은 표에 데이터가 있으면 작성기가 내용을 비교한다. 테이블 등록이 사라졌는데 저장소에 데이터가 남아 있으면 신규 생성을 중단한다. 이 5행 실습의 메모리 카탈로그를 복구하려면, 기존 커밋에서 보관한 URI를 사용한다. [5행 생성기](#code-seed) · [PyIceberg 테이블 작성 API](https://py.iceberg.apache.org/api/)

```bash
python scripts/seed.py --register s3://iceberg-native-poc/iceberg/NATIVE_POC/ACCESS_TEST/metadata/00001-fddc37ab-9a6f-42b9-94c8-1cd607eb184d.metadata.json
```

<a id="code-seed"></a>

### 카탈로그·네임스페이스와 5행 Iceberg v2 데이터 생성 · `scripts/seed.py`

```python
"""Create the lab catalog/namespace and commit one five-row Iceberg v2 snapshot."""
import getpass
import argparse

import pyarrow as pa
from pyarrow import fs
import requests
from pyiceberg.catalog import load_catalog

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--register", metavar="METADATA_S3_URI", help="Re-register a known committed snapshot after a PoC catalog restart")
args = parser.parse_args()
ca = "/etc/polaris/certs/ca.crt"
base = "https://polaris-443.native-iceberg.test"
storage = "https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com"
admin = "root"
password = getpass.getpass("Polaris root OAuth client secret: ")
writer_id = getpass.getpass("MinIO writer access key ID: ")
writer_key = getpass.getpass("MinIO writer secret key: ")
session = requests.Session()
session.trust_env = False
session.verify = ca
token = session.post(base + "/api/catalog/v1/oauth/tokens", auth=(admin, password),
                     data={"grant_type":"client_credentials","scope":"PRINCIPAL_ROLE:ALL"}, timeout=15)
token.raise_for_status()
session.headers.update({"Authorization":"Bearer " + token.json()["access_token"], "Polaris-Realm":"POLARIS"})
catalog_url = base + "/api/management/v1/catalogs"
spec = {"name":"native_catalog", "type":"INTERNAL", "readOnly":False,
        "properties":{"default-base-location":"s3://iceberg-native-poc/iceberg"},
        "storageConfigInfo":{"storageType":"S3","allowedLocations":["s3://iceberg-native-poc"],
                             "endpointInternal":storage,"pathStyleAccess":True,"region":"us-east-1"}}
current = session.get(catalog_url + "/native_catalog", timeout=15)
if current.status_code == 404:
    created = session.post(catalog_url, json={"catalog":spec}, timeout=20)
    created.raise_for_status()
else:
    current.raise_for_status()
    existing = current.json()
    existing = existing.get("catalog", existing)
    assert existing["properties"]["default-base-location"] == spec["properties"]["default-base-location"]
    assert existing["storageConfigInfo"]["endpointInternal"] == storage

options = {"type":"rest", "uri":base + "/api/catalog", "warehouse":"native_catalog",
           "credential":f"{admin}:{password}", "scope":"PRINCIPAL_ROLE:ALL",
           "oauth2-server-uri":base + "/api/catalog/v1/oauth/tokens",
           "header.Polaris-Realm":"POLARIS", "header.X-Iceberg-Access-Delegation":"",
           "ssl.cabundle":ca, "s3.endpoint":storage, "s3.region":"us-east-1",
           "s3.access-key-id":writer_id, "s3.secret-access-key":writer_key,
           "s3.force-virtual-addressing":"false",
           "py-io-impl":"pyiceberg.io.pyarrow.PyArrowFileIO"}
catalog = load_catalog("lake", **options)
catalog.create_namespace_if_not_exists("NATIVE_POC")
name = ("NATIVE_POC", "ACCESS_TEST")
schema = pa.schema([("ID", pa.int64()), ("ITEM_NAME", pa.string()),
                    ("QUANTITY", pa.int64()), ("STATUS", pa.string())])
data = pa.Table.from_arrays([[1,2,3,4,5], ["ENGINE","SENSOR","RADAR","ANTENNA","CONTROL_UNIT"],
                             [100,200,300,400,500], ["PASS","PASS","FAIL","PASS","FAIL"]], schema=schema)
location = "s3://iceberg-native-poc/iceberg/NATIVE_POC/ACCESS_TEST"
if catalog.table_exists(name):
    table = catalog.load_table(name)
elif args.register:
    if not args.register.startswith(location + "/metadata/") or not args.register.endswith(".metadata.json"):
        raise ValueError("Supply the committed metadata URI under this lab table's metadata prefix")
    table = catalog.register_table(name, args.register)
else:
    s3 = fs.S3FileSystem(access_key=writer_id, secret_key=writer_key, region="us-east-1",
                         scheme="https", endpoint_override="ai-platform.subnet0lab23ai.labswoko.oraclevcn.com", tls_ca_file_path=ca)
    prefix = location.removeprefix("s3://")
    if s3.get_file_info(fs.FileSelector(prefix, allow_not_found=True)):
        raise RuntimeError("Storage already has files. Use --register with the known committed metadata URI.")
    table = catalog.create_table(name, schema=schema, location=location,
                                 properties={"format-version":"2","write.parquet.compression-codec":"snappy"})
if table.location().rstrip("/") != location:
    raise RuntimeError("Existing table uses a different location.")
if table.current_snapshot() is None:
    table.append(data)
table.refresh()
if table.scan().to_arrow().sort_by("ID").to_pylist() != data.to_pylist():
    raise RuntimeError("Existing snapshot differs from the fixture; no rows were appended to it.")
print("SNAPSHOT", table.current_snapshot().snapshot_id)
print("METADATA", table.metadata_location)
for task in table.scan().plan_files():
    key = task.file.file_path.removeprefix("s3://iceberg-native-poc/")
    print("PARQUET_URI", f"https://iceberg-native-poc.s3.us-east-1.amazonaws.com/{key}")
```

<a id="oracle"></a>

## 6. Oracle DB 서버 구성

DB서버 VM `db-26-2`(`10.0.19.2`)에 Oracle 패키지, TLS Wallet과 네트워크 권한을 구성한다. 셸 명령은 이 서버의 저장소 루트에서 OS 계정 `oracle`로 실행한다. SQL*Plus 예제는 DBA 작업과 애플리케이션 소유자 작업을 나눠 실행한다. 인스턴스는 `orcl`, PDB는 `ORCLPDB2`, 리스너는 `LISTENER`다.

### 6-1. 설치 상태 확인

```bash
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
export PATH="/home/oracle/app/product/oracle/dbhome/bin:$PATH"
lsnrctl services
sqlplus -L '/ as sysdba' @sql/00-preflight.sql
```

`CDB$ROOT`와 대상 PDB에 `C##CLOUD$SERVICE.DBMS_CLOUD`, `C##ADP$SERVICE.DBMS_CATALOG`, `C##ADP$SERVICE.DBMS_SHARE`가 있고 패키지와 본문이 `VALID`여야 한다. 대상 PDB는 `READ WRITE`여야 한다. `DBMS_CATALOG`을 포함한 Data Studio 설치는 23.26.2부터 제공되며, 원 실습은 23.26.4에서 수행했다. [Oracle Data Studio 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/data-studio-family-packages.html)

패키지가 빠진 **새 실습 CDB**에서는 Oracle Home에 포함된 스크립트를 사용한다. 아래 명령은 순서대로 `catclouduser.sql`, `dbms_cloud_install.sql`, `data_studio_install.sql`을 catcon으로 실행하며 각 단계의 로그를 확인한다. 이 설치는 CDB와 PDB들에 영향을 주므로 기존 DB에서는 해당 RU와 설치 범위를 DBA가 정한다. 이미 유효한 환경은 Wallet 단계로 간다. [Oracle DBMS_CLOUD 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/installing-dbms_cloud.html)

```bash
bash scripts/oracle-packages.sh
sqlplus -L '/ as sysdba' @sql/00-preflight.sql
```

<a id="src-dba"></a>

<a id="code-00-preflight"></a>

#### 버전·PDB·패키지 검사 SQL · `sql/00-preflight.sql`

```sql
whenever sqlerror exit sql.sqlcode
set lines 200 pages 70
-- CDB 루트에서 버전과 대상 PDB의 열림 상태를 확인한다.
select sys_context('USERENV','CON_NAME') container_name from dual;
select banner_full from v$version;
select name, open_mode from v$pdbs order by con_id;
-- 패키지 명세와 본문이 모두 VALID인지 컨테이너별로 확인한다.
select con_id, owner, object_name, object_type, status from cdb_objects
where object_name in ('DBMS_CLOUD','DBMS_SHARE','DBMS_CATALOG')
and object_type in ('PACKAGE','PACKAGE BODY') order by con_id, object_name, object_type;
select property_name, property_value from database_properties where property_name='SSL_WALLET';
select patch_id, status, action, action_time from dba_registry_sqlpatch order by action_time desc;
exit success
```

<a id="code-oracle-packages"></a>

#### Oracle Home에 포함된 패키지 설치 · `scripts/oracle-packages.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
# db-26-2의 Oracle Home에 포함된 설치 파일을 사용한다. 먼저 00-preflight.sql로 패키지 상태를 확인한다.
admin="$ORACLE_HOME/rdbms/admin"
logs=$(mktemp -d "${TMPDIR:-/tmp}/iceberg-catcon.XXXXXXXX")
echo "catcon logs: $logs"
for file in catclouduser.sql dbms_cloud_install.sql data_studio_install.sql; do
    [[ -r $admin/$file ]] || { echo "Missing $admin/$file" >&2; exit 1; }
done
for file in catclouduser.sql dbms_cloud_install.sql data_studio_install.sql; do
    # catcon은 여러 컨테이너에서 실행된다. 각 단계의 로그를 확인한 뒤 다음 패키지를 설치한다.
    "$ORACLE_HOME/perl/bin/perl" "$admin/catcon.pl" -u SYS -force_pdb_mode 'READ WRITE' \
        -b "${file%.sql}" -d "$admin" -l "$logs" "$file"
    echo "Review $logs for $file before continuing."
    read -rp 'Type OK after reviewing this stage: ' reply
    [[ $reply == OK ]] || exit 1
done
```

### 6-2. 아웃바운드 HTTPS용 Wallet

DB서버 VM에서 [DNS·TLS 확인](#dns)을 먼저 통과한다. `00-preflight.sql`과 대상 PDB의 `DATABASE_PROPERTIES`에서 `SSL_WALLET`을 확인한다. 기존 Wallet 경로가 있으면 이를 `WALLET_DIR`에 넣고 기존 인증서에 실습 CA를 추가한다. 다음은 **새 Wallet** 예제다. Oracle OS 계정이 해당 디렉터리에 쓸 수 있어야 한다.

```bash
install -d -m 0700 "/home/oracle/wallets/ssl"
test -f "/home/oracle/wallets/ssl/ewallet.p12" || orapki wallet create -wallet "/home/oracle/wallets/ssl" -auto_login
# 신규 Wallet에 CA가 없을 때 실행
orapki wallet add -wallet "/home/oracle/wallets/ssl" -trusted_cert -cert "/home/oracle/native-iceberg-poc/certs/native-poc-ca.crt"
orapki wallet display -wallet "/home/oracle/wallets/ssl" -summary
```

패스워드는 프롬프트에서 입력한다. 여러 CA를 사용하면 루트와 필요한 중간 CA의 공개 인증서를 파일별로 추가한다. 다음 단계가 `SSL_WALLET`에 지정하는 값은 서버 측 절대 경로다. 별도의 클라이언트 인증서를 사용하지 않는 이 실습에서는 CA 신뢰로 서버를 검증한다. [Oracle DBMS_CLOUD 구성 검증](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/verify-configuration-dbms_cloud.html)

### 6-3. PDB 사용자와 루트·PDB 권한

`SYSDBA`로 대상 PDB에 접속한다. 아래 `ORCLPDB2` 및 `USERS`를 실제 PDB·실습용 테이블스페이스 이름으로 바꾼다. **신규 사용자**일 때만 아래를 실행한다. SQL*Plus `PASSWORD`가 새 패스워드를 두 번 묻는다.

```sql
ALTER SESSION SET CONTAINER=ORCLPDB2;
CREATE USER IBG_POC NO AUTHENTICATION DEFAULT TABLESPACE USERS QUOTA 100M ON USERS;
PASSWORD IBG_POC
EXIT
```

새 루트 세션에서 스크립트를 실행한다. Wallet 경로가 기존 값과 다르면 멈추므로 먼저 운영자가 올바른 경로를 확인한다.

```bash
install -d -m 0700 "/home/oracle/iceberg-lab/external-logs"
sqlplus -L '/ as sysdba' @sql/01-dba.sql
```

스크립트는 루트의 `C##CLOUD$SERVICE`, PDB의 서비스 계정과 `IBG_POC`에 세 FQDN의 443 `HTTP` ACE를 구성한다. 전송은 HTTPS다. PDB 사용자에게 패키지 실행 및 테이블·뷰·갱신 작업 생성 권한을 준다. 외부 테이블의 `DEFAULT DIRECTORY`는 전용 `ICEBERG_LAB_LOG`로 지정한다. Oracle OS 계정의 디렉터리 쓰기 권한과 PDB 사용자의 `READ`, `WRITE`가 모두 필요하다. 이 RU에서는 `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`에 `logdir`를 지정해도 `DATA_PUMP_DIR` 확인에서 `ORA-06564`가 재현됐다. 7-3단계는 `DBMS_CLOUD.GET_OBJECT`로 객체를 읽고, 전용 디렉터리를 명시한 `ORGANIZATION EXTERNAL TYPE ORACLE_BIGDATA` DDL로 두 테이블을 만든다. 실제 PDB에서 이 경로를 검증했다. [Oracle 서비스 계정 ACE](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/configure-dateabase-aces-for-dbms_cloud.html) · [DBMS_CLOUD 형식 옵션](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_cloud.html)

기본 디렉터리를 사용하는 `DBMS_CLOUD.CREATE_EXTERNAL_TABLE` 예제는 [DATA_PUMP_DIR 설정](#datapump)에서 실행한다.

<a id="code-01-dba"></a>

#### DBA 설정과 대상 PDB 권한 부여 SQL · `sql/01-dba.sql`

```sql
-- SYSDBA로 CDB$ROOT에서 시작한다. 공통 서비스 계정에 필요한 Wallet과 호스트 ACE를 먼저 설정한다.
whenever sqlerror exit sql.sqlcode rollback
set verify off serveroutput on
begin
  if sys_context('USERENV','CON_NAME') <> 'CDB$ROOT' then
    raise_application_error(-20001,'Start in CDB$ROOT');
  end if;
end;
/
@@wallet.sql
@@https-ace.sql
alter session set container=ORCLPDB2;
@@wallet.sql
-- 여기서부터 ORCLPDB2의 로컬 사용자 IBG_POC에 패키지 실행 권한과 실습 객체 생성 권한을 부여한다.
grant create session, create table, create view, create job to IBG_POC;
grant ADPUSER to IBG_POC;
grant execute on C##CLOUD$SERVICE.DBMS_CLOUD to IBG_POC;
grant execute on C##ADP$SERVICE.DBMS_CATALOG to IBG_POC;
grant execute on C##ADP$SERVICE.DBMS_SHARE to IBG_POC;
declare
  existing_path varchar2(4000);
begin
  select max(directory_path) into existing_path from dba_directories where directory_name='ICEBERG_LAB_LOG';
  if existing_path is null then
    execute immediate 'create directory ICEBERG_LAB_LOG as '||dbms_assert.enquote_literal('/home/oracle/iceberg-lab/external-logs');
  elsif existing_path <> '/home/oracle/iceberg-lab/external-logs' then
    raise_application_error(-20005,'Existing ICEBERG_LAB_LOG points to a different path');
  end if;
end;
/
-- 외부 테이블 로그를 쓸 디렉터리다. 실제 OS 경로에도 Oracle 계정의 쓰기 권한이 필요하다.
grant read, write on directory ICEBERG_LAB_LOG to IBG_POC;
@@https-ace.sql
select host, lower_port, upper_port, principal, privilege from dba_host_aces
where principal in ('IBG_POC','C##CLOUD$SERVICE')
and host in ('polaris-443.native-iceberg.test','iceberg-native-poc.s3.amazonaws.com','iceberg-native-poc.s3.us-east-1.amazonaws.com') order by host,principal,privilege;
exit success
```

<a id="code-wallet"></a>

#### DBA 스크립트에서 호출하는 Wallet 설정 · `sql/wallet.sql`

```sql
declare
  current_path varchar2(4000);
begin
  -- 현재 컨테이너에서 HTTPS 인증서 검증에 사용할 Wallet 경로를 확인한다.
  select max(property_value) into current_path from database_properties where property_name='SSL_WALLET';
  if current_path is null then
    execute immediate 'alter database property set SSL_WALLET=' || dbms_assert.enquote_literal('/home/oracle/wallets/ssl');
  -- 다른 Wallet을 사용하는 컨테이너라면 중단한다. 해당 Wallet에 내부 CA를 등록할지 먼저 확인한다.
  elsif rtrim(current_path,'/') <> rtrim('/home/oracle/wallets/ssl','/') then
    raise_application_error(-20002,'Use the current SSL_WALLET directory and import the lab CA there');
  end if;
end;
/
```

<a id="code-https-ace"></a>

#### 세 호스트에 HTTPS 443 ACE를 부여하는 SQL · `sql/https-ace.sql`

```sql
declare
  n number;
begin
  if sys_context('USERENV','CON_NAME') not in ('CDB$ROOT','ORCLPDB2') then
    raise_application_error(-20006,'Run in CDB$ROOT or ORCLPDB2');
  end if;
  -- 루트는 공통 서비스 계정, ORCLPDB2는 서비스 계정과 IBG_POC에 적용한다.
  for target in (select h.column_value host, u.column_value grantee from table(sys.odcivarchar2list(
      'polaris-443.native-iceberg.test','iceberg-native-poc.s3.amazonaws.com','iceberg-native-poc.s3.us-east-1.amazonaws.com')) h
      cross join table(sys.odcivarchar2list('C##CLOUD$SERVICE','IBG_POC')) u
      where u.column_value='C##CLOUD$SERVICE' or sys_context('USERENV','CON_NAME')='ORCLPDB2') loop
    -- HTTP는 Oracle ACE 권한명이다. 실제 요청은 명시한 세 호스트의 HTTPS 443으로 제한한다.
    select count(*) into n from dba_host_aces where host=target.host
      and lower_port=443 and upper_port=443 and principal=target.grantee
      and privilege='HTTP' and grant_type='GRANT' and inverted_principal='NO'
      and start_date is null and end_date is null;
    if n=0 then
      dbms_network_acl_admin.append_host_ace(host=>target.host,lower_port=>443,upper_port=>443,
        ace=>xs$ace_type(privilege_list=>xs$name_list('http'),principal_name=>target.grantee,
                         principal_type=>xs_acl.ptype_db));
    end if;
  end loop;
  commit;
end;
/
```

<a id="queries"></a>

## 7. IBG_POC로 카탈로그 마운트와 파일 조회

DB서버 VM `db-26-2`에서 `ORCLPDB2`의 `IBG_POC`로 직접 로그인한다. 5단계에서 기록한 `PARQUET_URI`를 준비한다.

### 7-1. Credential 생성과 카탈로그 마운트

DB서버 VM에 `python-oracledb`를 오프라인 설치한다. Python 예제는 패스워드를 숨겨 입력받아 PL/SQL 바인드로 전달한다. `NATIVE_POLARIS_SERVICE_CRED`는 토큰 엔드포인트에, `NATIVE_MINIO_CRED`는 MinIO의 SigV4 읽기에 사용한다. [생성 코드와 PL/SQL](#code-credentials)

```bash
python3 -m venv ~/.venvs/iceberg-oracle
source ~/.venvs/iceberg-oracle/bin/activate
python -m pip install --no-index --find-links=/srv/offline/wheels oracledb
python3 scripts/credentials.py
sqlplus -L "IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com" @sql/02-mount.sql
```

SQL*Plus가 `IBG_POC` 패스워드를 묻는다. 마운트 이름은 `MINIO_NATIVE_ONPREM`, REST 엔드포인트는 `https://polaris-443.native-iceberg.test/api/catalog/v1/native_catalog`다. 결과에 `NATIVE_POC ACCESS_TEST`가 있어야 한다. 기존 마운트나 Credential 이름이 있으면 그 설정이 이 실습을 가리키는지 먼저 확인한다. [마운트 SQL](#code-02-mount) · [Oracle DBMS_CATALOG](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_catalog.html)

<a id="src-sql"></a>

<a id="code-credentials"></a>

#### OAuth와 MinIO 자격 증명을 바인드로 생성 · `scripts/credentials.py`

```python
"""Run as the lab schema in its PDB; credentials are passed to PL/SQL as binds."""
import getpass
import oracledb

with oracledb.connect(user="IBG_POC", password=getpass.getpass("IBG_POC password: "), dsn="127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com") as db:
    with db.cursor() as c:
        c.execute("select sys_context('USERENV','SESSION_USER'),sys_context('USERENV','CON_NAME') from dual")
        if c.fetchone() != ("IBG_POC", "ORCLPDB2"):
            raise RuntimeError("Unexpected schema or PDB")
        c.execute("select credential_name from user_credentials")
        existing = {r[0] for r in c}
        if "NATIVE_POLARIS_SERVICE_CRED" not in existing:
            c.execute("""begin dbms_share.create_bearer_token_credential(
              credential_name=>'NATIVE_POLARIS_SERVICE_CRED',token_endpoint=>'https://polaris-443.native-iceberg.test/api/catalog/v1/oauth/tokens',
              client_id=>'root',client_secret=>:secret,token_scope=>'PRINCIPAL_ROLE:ALL',
              token_refresh_rate=>59,grant_type=>'client_credentials'); end;""",
              secret=getpass.getpass("Polaris OAuth secret: "))
        if "NATIVE_MINIO_CRED" not in existing:
            c.execute("""begin dbms_cloud.create_credential(credential_name=>'NATIVE_MINIO_CRED',
              username=>:access_id,password=>:secret); end;""", access_id=getpass.getpass("MinIO read access key ID: "),
              secret=getpass.getpass("MinIO read secret key: "))
        c.execute("select credential_name,enabled from user_credentials where credential_name in ('NATIVE_POLARIS_SERVICE_CRED','NATIVE_MINIO_CRED')")
        print(c.fetchall())
```

<a id="code-02-mount"></a>

#### Iceberg REST 카탈로그 마운트 SQL · `sql/02-mount.sql`

```sql
-- ORCLPDB2에 IBG_POC로 직접 접속한다. 마운트가 이미 있으면 기존 설정을 사용한다.
whenever sqlerror exit sql.sqlcode
set verify off
declare
  n number;
begin
  if sys_context('USERENV','SESSION_USER') <> 'IBG_POC' or sys_context('USERENV','PROXY_USER') is not null
     or sys_context('USERENV','CON_NAME') <> 'ORCLPDB2' then
    raise_application_error(-20003,'Connect directly as IBG_POC');
  end if;
  select count(*) into n from user_mounted_catalogs where catalog_name='MINIO_NATIVE_ONPREM';
  if n=0 then
    -- catalog_credential은 Polaris OAuth 토큰용이고 data_storage_credential은 MinIO S3 서명용이다.
    dbms_catalog.mount_iceberg(catalog_name=>'MINIO_NATIVE_ONPREM',
      endpoint=>'https://polaris-443.native-iceberg.test/api/catalog/v1/native_catalog',
      catalog_credential=>'NATIVE_POLARIS_SERVICE_CRED',data_storage_credential=>'NATIVE_MINIO_CRED',
      configuration=>sys.json_object_t('{"bucketRegion":"us-east-1","namespaceSeparator":"%1F"}'),
      enabled=>true,catalog_type=>'ICEBERG_POLARIS');
  end if;
end;
/
select catalog_name, catalog_type, is_enabled from user_mounted_catalogs where catalog_name='MINIO_NATIVE_ONPREM';
select owner, table_name from table(dbms_catalog.get_tables('MINIO_NATIVE_ONPREM'));
exit success
```

<a id="snapshot"></a>

### 7-2. Iceberg의 현재 스냅샷을 SQL로 조회

PDB에서 `IBG_POC`로 다음 SQL을 실행하면 Polaris가 가리키는 현재 스냅샷과 Oracle이 사용할 메타데이터 URL을 함께 볼 수 있다. URL의 호스트가 1단계에서 확인한 리전 버킷 이름인지 대조한다.

```sql
SELECT JSON_VALUE(metadata, '$.tableDetails.metadataLocationURL') AS metadata_uri,
       JSON_VALUE(metadata, '$.tableDetails.metadataDetails.metadata."current-snapshot-id"') AS snapshot_id
FROM TABLE(DBMS_CATALOG.GET_TABLES(
  catalog_name => 'MINIO_NATIVE_ONPREM', schema_name => 'NATIVE_POC',
  table_name => 'ACCESS_TEST', column_flags => 8));
```

DB서버 VM의 저장소 루트에서 아래 스크립트를 실행하면 생성한 SELECT로 실제 행과 집계까지 읽는다.

```bash
sqlplus -L "IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com" @sql/03-read-iceberg.sql
```

`GET_TABLES`에서 메타데이터 HTTPS URI와 스냅샷 ID를 읽고, `GENERATE_TABLE_SELECT`가 반환한 SQL을 열어 행과 집계를 출력한다. 이 SQL은 실제 파일을 읽는다. 테이블 목록이나 생성된 SQL 텍스트만 조회한 상태와 구분해 판정한다. 직접 비밀번호 로그인에서 `SESSION_USER=IBG_POC`, `PROXY_USER IS NULL`을 확인한다. [실행 SQL](#code-03-read-iceberg)

<a id="code-03-read-iceberg"></a>

#### 스냅샷과 생성 SQL로 행·집계 조회 · `sql/03-read-iceberg.sql`

```sql
whenever sqlerror exit sql.sqlcode
set lines 220 pages 80 long 20000
select sys_context('USERENV','SESSION_USER') login_user, sys_context('USERENV','PROXY_USER') proxy_user,
       sys_context('USERENV','CON_NAME') pdb from dual;
-- Polaris에서 현재 스냅샷 ID와 메타데이터 URL을 얻는다.
select json_value(metadata,'$.tableDetails.metadataLocationURL') metadata_uri,
       json_value(metadata,'$.tableDetails.metadataDetails.metadata."current-snapshot-id"') snapshot_id
from table(dbms_catalog.get_tables(catalog_name=>'MINIO_NATIVE_ONPREM',schema_name=>'NATIVE_POC',
                                   table_name=>'ACCESS_TEST',column_flags=>8));
select dbms_catalog.generate_table_select('MINIO_NATIVE_ONPREM','NATIVE_POC','ACCESS_TEST') generated_sql from dual;

variable rows_out refcursor
variable totals refcursor
declare
  stmt clob;
begin
  -- 생성된 SELECT의 끝 세미콜론을 제거해 하위 쿼리로 실행한다. 행 조회와 집계 모두 실제 객체를 읽는다.
  stmt:=regexp_replace(dbms_catalog.generate_table_select('MINIO_NATIVE_ONPREM','NATIVE_POC','ACCESS_TEST'),
                       ';[[:space:]]*$', '');
  open :rows_out for 'select id,item_name,quantity,status from ('||stmt||') order by id';
  open :totals for
    'select count(*) rows_read, sum(quantity) quantity, count(case when status=''PASS'' then 1 end) passed,
     count(case when status=''FAIL'' then 1 end) failed from ('||stmt||')';
end;
/
print rows_out
print totals
exit success
```

<a id="views"></a>

### 7-3. 객체 파일 연결과 Oracle 뷰

스크립트에는 현재 `XT_ACCESS_FILE`의 Parquet URI가 들어 있다. 새 데이터를 생성하면 `seed.py`가 출력한 `PARQUET_URI`로 해당 한 줄을 바꾼다. 이미 구성된 VM에서는 아래 SELECT로 바로 조회한다.

```bash
sqlplus -L "IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com" @sql/04-objects-and-views.sql
```

| 접근 방법 | 스크립트가 실행하는 작업 | 읽는 범위 |
| --- | --- | --- |
| 객체 내용 | `DBMS_CLOUD.GET_OBJECT`로 metadata JSON을 BLOB으로 읽고 크기·스냅샷 ID를 조회 | URI가 지정한 객체 하나 |
| Iceberg 뷰 `V_ACCESS_TEST` | `GET_TABLES`의 현재 metadata URI로 `XT_ACCESS_ICEBERG`를 생성하고 그 위에 Oracle 뷰를 생성 | 그 메타데이터 버전이 참조하는 Iceberg 테이블 |
| 파일 뷰 `V_ACCESS_FILE` | Parquet 한 개를 `XT_ACCESS_FILE`에 연결하고 뷰를 생성 | 지정한 파일 한 개 |

```sql
SELECT id, item_name, quantity, status FROM V_ACCESS_TEST ORDER BY id;
SELECT status, COUNT(*) AS rows_read, SUM(quantity) AS quantity
FROM V_ACCESS_TEST GROUP BY status ORDER BY status;
SELECT COUNT(*) AS file_rows FROM V_ACCESS_FILE;
```

첫 번째 뷰의 기대값은 5행, 두 번째 쿼리는 `FAIL 2 / 800`, `PASS 3 / 700`이다. 파일 뷰는 지정한 파일에 있는 행만 반환한다. **새 Iceberg 커밋을 조회할 때는 7-2단계에서 SQL을 다시 생성한다.** 7-3단계의 Iceberg 외부 테이블은 생성 당시 metadata URI에 고정된다. 다른 버전을 게시하려면 새 이름으로 외부 테이블을 만들고 검증 후 뷰 대상을 바꾼다. 7-3단계는 새 이름에 한 번 실행하는 DDL이다. 일부 객체가 이미 있으면 `USER_OBJECTS`, `USER_EXTERNAL_TABLES`에서 확인하고 미완료 구문부터 진행한다. [객체·외부 테이블·뷰 SQL](#code-04-objects-and-views) · [Oracle Iceberg 외부 테이블 예제](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/oracle_bigdata-accessing-apache-iceberg.html) · [Oracle Parquet 외부 테이블](https://docs.oracle.com/en/database/oracle/oracle-database/26/lkhse/Query-Files-with-External-Tables.html)

<a id="code-04-objects-and-views"></a>

#### 객체 읽기·외부 테이블·Oracle 뷰 생성 SQL · `sql/04-objects-and-views.sql`

```sql
-- IBG_POC에서 최초 한 번 실행한다. 새로 생성한 데이터는 아래 Parquet 주소에 seed.py가 출력한 PARQUET_URI를 넣는다.
whenever sqlerror exit sql.sqlcode
set verify off lines 200
variable meta_uri varchar2(4000)
variable parquet_uri varchar2(4000)
begin
  if sys_context('USERENV','CON_NAME') <> 'ORCLPDB2' or sys_context('USERENV','SESSION_USER') <> 'IBG_POC' then
    raise_application_error(-20003,'Connect as IBG_POC in ORCLPDB2');
  end if;
  select json_value(metadata,'$.tableDetails.metadataLocationURL') into :meta_uri
  from table(dbms_catalog.get_tables(catalog_name=>'MINIO_NATIVE_ONPREM',schema_name=>'NATIVE_POC',
                                     table_name=>'ACCESS_TEST',column_flags=>8));
  :parquet_uri := 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet';
  if :meta_uri is null or instr(:meta_uri,'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/')<>1
     or instr(:parquet_uri,'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/')<>1 or not regexp_like(:parquet_uri,'[.]parquet$') then
    raise_application_error(-20004,'Check the regional bucket host and PARQUET_URI');
  end if;
end;
/
-- MinIO 읽기 자격 증명으로 메타데이터 객체를 받아 바이트 수와 스냅샷 ID를 확인한다.
select dbms_lob.getlength(b) bytes, json_value(b,'$."current-snapshot-id"') snapshot_id
from (select dbms_cloud.get_object(credential_name=>'NATIVE_MINIO_CRED',object_uri=>:meta_uri) b from dual);

-- 이 메타데이터 파일이 가리키는 Iceberg 스냅샷 전체를 외부 테이블로 연결한다.
begin
  execute immediate q'~create table XT_ACCESS_ICEBERG
    (ID number(20), ITEM_NAME varchar2(4000 byte), QUANTITY number(20), STATUS varchar2(4000 byte))
    organization external (type oracle_bigdata default directory ICEBERG_LAB_LOG
    access parameters (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
com.oracle.bigdata.access_protocol=iceberg
    ) location (~' || dbms_assert.enquote_literal('iceberg:'||:meta_uri) || '))';
end;
/
create view V_ACCESS_TEST as
select id,item_name,quantity,status from XT_ACCESS_ICEBERG;

-- 이 외부 테이블과 뷰는 지정한 Parquet 객체 한 개를 읽는다.
begin
  execute immediate q'~create table XT_ACCESS_FILE
    (ID number(20), ITEM_NAME varchar2(4000 byte), QUANTITY number(20), STATUS varchar2(4000 byte))
    organization external (type oracle_bigdata default directory ICEBERG_LAB_LOG
    access parameters (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
    ) location (~' || dbms_assert.enquote_literal(:parquet_uri) || '))';
end;
/
create view V_ACCESS_FILE as
select id,item_name,quantity,status from XT_ACCESS_FILE;

select * from V_ACCESS_TEST order by id;
select status,count(*) rows_read,sum(quantity) quantity from V_ACCESS_TEST group by status order by status;
select count(*) file_rows,sum(quantity) file_quantity from V_ACCESS_FILE;
exit success
```

<a id="result"></a>

## 8. 조회 결과와 장애 진단

DB서버 VM에서 `IBG_POC`로 아래 SQL을 실행한다. 두 행의 `ROW_COUNT`가 모두 5이고 `TOTAL_QUANTITY`가 모두 1500이면 두 뷰가 예제 데이터를 읽은 것이다.

```sql
SELECT 'V_ACCESS_TEST' AS source_name, COUNT(*) AS row_count, SUM(quantity) AS total_quantity
FROM v_access_test
UNION ALL
SELECT 'V_ACCESS_FILE', COUNT(*), SUM(quantity) FROM v_access_file;
```

7-2단계의 생성 SQL에서 기대하는 상세 행은 다음과 같다.

| ID | ITEM_NAME | QUANTITY | STATUS |
| ---: | --- | ---: | --- |
| 1 | ENGINE | 100 | PASS |
| 2 | SENSOR | 200 | PASS |
| 3 | RADAR | 300 | FAIL |
| 4 | ANTENNA | 400 | PASS |
| 5 | CONTROL_UNIT | 500 | FAIL |

**합격 기준은 5행, 수량 합계 1500, PASS 3건, FAIL 2건이다.** 2026-12-10 Polaris VM에 DNS와 Polaris를 함께 배치하고 Object storage VM의 구 Polaris를 중지한 뒤, 실제 `IBG_POC` 직접 로그인에서 이 값을 확인했다. 두 뷰도 각각 5행과 1500을 반환했고, 개별 서명 요청으로 metadata JSON, manifest list, manifest, Parquet를 모두 읽었다.

실제 SQL 실행 구간에 MinIO는 DB서버 VM에서 버킷 호스트명으로 보낸 Parquet GET에 `200`, Polaris VM에서 내부 이름으로 보낸 메타데이터 GET에 `206`을 반환했다. [실제 배치 검증 기록](docs/verification.md#current)

<a id="troubleshooting"></a>

### 어느 단계에서 실패했는지 확인하기

DNS 요청을 확인하려면 Polaris VM의 별도 터미널에서 다음 명령을 실행한 후 DB서버 VM에서 7단계 조회를 반복한다. 확인이 끝나면 `Ctrl+C`로 캡처를 종료한다.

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
| 카탈로그 목록은 보이지만 파일 조회 실패 | [현재 스냅샷 조회](#snapshot)에서 반환한 리전 URL로 `DBMS_CLOUD.GET_OBJECT`를 확인하고 같은 시각의 MinIO 요청 호스트·상태 코드와 대조 |
| 외부 테이블 생성에서 `ORA-06564` | [객체와 뷰](#views)의 로그 디렉터리와 권한 확인. 기본 디렉터리를 참조하는 방식은 [DATA_PUMP_DIR 설정](#datapump) 확인 |

<a id="datapump"></a>

## 선택 구성 · DATA_PUMP_DIR을 사용하는 DBMS_CLOUD 경로

현재 PoC PDB에서는 `DATA_PUMP_DIR` 객체가 이미 존재한다. 실습의 두 뷰는 `ICEBERG_LAB_LOG`를 사용한다. 기본 디렉터리를 참조하는 `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`도 사용할 때는 DBA가 다음 순서로 적용한다. 이 권한의 범위는 해당 디렉터리의 파일 전체이므로 기존 덤프·로그의 용도를 먼저 확인한다. [Oracle의 DBMS_CLOUD 사용자 권한 예제](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/grant-minimal-privileges-user-role-use-dbms_cloud.html)

**1. 대상 PDB에서 경로와 현재 직접 권한을 조회한다.** 출력에 나온 물리 경로가 DB서버 VM에 있는지, Oracle OS 계정이 읽고 쓸 수 있는지도 확인한다.

```bash
sqlplus -L '/ as sysdba' @sql/05-data-pump-dir.sql "ORCLPDB2" CHECK -
test -d /home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051 && test -r /home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051 && test -w /home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051 && test -x /home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051 && echo 'OS access OK'
```

**2. 객체가 있으면 기존 경로에 권한을 부여한다.** `GRANT_EXISTING`은 대상 PDB에서 아래 DDL을 실행한다. 마지막 조회에 `IBG_POC READ`, `IBG_POC WRITE`가 나오면 완료다.

```bash
sqlplus -L '/ as sysdba' @sql/05-data-pump-dir.sql "ORCLPDB2" GRANT_EXISTING -
```

```sql
GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
```

**3. 객체가 실제로 누락된 신규 실습 PDB에서만 생성한다.** Oracle은 일반적으로 PDB별 기본 Data Pump 경로를 제공한다. DBA가 누락 사유를 확인하고 신규 경로를 지정한 경우에 다음을 실행한다. OS 디렉터리를 먼저 만들고, 그 다음 Oracle 디렉터리 객체를 생성한다. 기존 객체가 발견되면 이 모드는 중단한다. [Oracle CREATE DIRECTORY](https://docs.oracle.com/en/database/oracle/oracle-database/26/sqlrf/CREATE-DIRECTORY.html) · [Oracle Data Pump의 파일 위치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/oracle-data-pump-overview.html)

```bash
sudo install -d -o "$(id -un)" -g "$(id -gn)" -m 0700 /home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051
sqlplus -L '/ as sysdba' @sql/05-data-pump-dir.sql "ORCLPDB2" CREATE_AND_GRANT /home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051
```

예시 PDB 이름을 `ORCLPDB2`로 두면 실행되는 DDL은 다음과 같다.

```sql
CREATE DIRECTORY DATA_PUMP_DIR AS '/home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051';
GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
```

[DATA_PUMP_DIR 확인·생성·권한 부여 스크립트](#code-05-data-pump-dir)

기본 디렉터리 사용 권한을 부여한 환경에서는 `IBG_POC`로 다시 로그인해 다음 패키지 방식도 시험할 수 있다. 아래 URI는 이 PDB에서 조회한 Parquet 파일이다. `XT_CLOUD_FILE`은 이 예제 전용 신규 이름이다. 실제 PoC에서 상시 설치한 두 뷰는 7-3단계에서 지정한 전용 디렉터리를 사용한다. [Oracle의 Parquet 외부 테이블 예제](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/oracle_bigdata-accessing-files.html)

```sql
BEGIN
  DBMS_CLOUD.CREATE_EXTERNAL_TABLE(
    table_name      => 'XT_CLOUD_FILE',
    credential_name => 'NATIVE_MINIO_CRED',
    file_uri_list   => 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet',
    format          => '{"type":"parquet"}');
END;
/
SELECT COUNT(*) AS file_rows, SUM(quantity) AS quantity FROM XT_CLOUD_FILE;
```

<a id="code-05-data-pump-dir"></a>

### DATA_PUMP_DIR 확인·생성·권한 부여 SQL · `sql/05-data-pump-dir.sql`

```sql
-- SYSDBA로 실행한다. 인수는 대상 PDB, 작업 모드, OS 절대 경로 순이다. 경로를 쓰지 않는 모드는 -를 전달한다.
whenever oserror exit failure
whenever sqlerror exit sql.sqlcode rollback
set verify off
set linesize 220
set pagesize 60
column directory_name format a20
column directory_path format a110
column grantee format a24
define target_pdb=&1
define operation=&2
define dp_path=&3
begin
  if upper('&&target_pdb') <> 'ORCLPDB2' then raise_application_error(-20010,'Expected ORCLPDB2'); end if;
end;
/
alter session set container=ORCLPDB2;
set serveroutput on
select sys_context('USERENV','CON_NAME') as current_pdb from dual;
declare
  operation varchar2(32) := upper('&&operation');
  requested_path varchar2(4000) := '&&dp_path';
  current_path varchar2(4000);
  user_count number;
begin
  if sys_context('USERENV','CON_NAME') in ('CDB$ROOT','PDB$SEED')
     or sys_context('USERENV','CON_NAME') <> 'ORCLPDB2' then
    raise_application_error(-20010,'Use the target application PDB');
  end if;
  if operation not in ('CHECK','GRANT_EXISTING','CREATE_AND_GRANT') then
    raise_application_error(-20011,'Use CHECK, GRANT_EXISTING or CREATE_AND_GRANT');
  end if;
  select max(directory_path) into current_path from dba_directories where directory_name='DATA_PUMP_DIR';
  dbms_output.put_line('PDB='||sys_context('USERENV','CON_NAME')||
                       ' DATA_PUMP_DIR='||nvl(current_path,'(missing)'));
  if operation <> 'CHECK' then
    select count(*) into user_count from dba_users where username='IBG_POC';
    if user_count <> 1 then raise_application_error(-20012,'Create the PDB user IBG_POC first'); end if;
    -- CHECK는 조회만 한다. GRANT_EXISTING은 기존 경로에 권한을 부여하고 CREATE_AND_GRANT는 새 디렉터리 객체를 만든다.
    if operation='CREATE_AND_GRANT' then
      if current_path is not null then
        raise_application_error(-20013,'Directory already exists; review its path with CHECK');
      end if;
      if not regexp_like(requested_path,'^/[A-Za-z0-9_./-]+$')
         or regexp_like(requested_path,'(^|/)[.][.]?(/|$)') or requested_path='/' then
        raise_application_error(-20014,'Provide the prepared absolute Linux directory path');
      end if;
      -- OS 디렉터리를 먼저 준비한다. CREATE DIRECTORY는 해당 경로를 가리키는 DB 객체만 만든다.
      execute immediate 'create directory DATA_PUMP_DIR as ' || dbms_assert.enquote_literal(requested_path);
    elsif current_path is null then
      raise_application_error(-20015,'DATA_PUMP_DIR is missing; review PDB provisioning first');
    end if;
    execute immediate 'grant read, write on directory DATA_PUMP_DIR to IBG_POC';
  end if;
end;
/
select directory_name,directory_path from dba_directories where directory_name='DATA_PUMP_DIR';
select grantee,privilege,grantable from dba_tab_privs
where type='DIRECTORY' and table_name='DATA_PUMP_DIR' and grantee='IBG_POC'
order by privilege;
exit success
```

<a id="sources"></a>

## 파일별 코드 위치

| 구성 단계 | README 안의 원문 |
| --- | --- |
| 공통 설정 | [lab.env.example](#code-lab-env) · [common.sh](#code-common) |
| 사설 DNS·TLS | [dns.sh](#code-dns) · [resolver.sh](#code-resolver) · [tls-csr.sh](#code-tls-csr) · [check-dns-tls.sh](#code-check-dns-tls) |
| MinIO·Polaris·예제 데이터 | [services.sh](#code-services) · [storage.sh](#code-storage) · [seed.py](#code-seed) |
| DBA 설정 | [00-preflight.sql](#code-00-preflight) · [oracle-packages.sh](#code-oracle-packages) · [01-dba.sql](#code-01-dba) · [wallet.sql](#code-wallet) · [https-ace.sql](#code-https-ace) · [05-data-pump-dir.sql](#code-05-data-pump-dir) |
| 카탈로그·외부 테이블·뷰 | [credentials.py](#code-credentials) · [02-mount.sql](#code-02-mount) · [03-read-iceberg.sql](#code-03-read-iceberg) · [04-objects-and-views.sql](#code-04-objects-and-views) |

<a id="operations"></a>

## 서비스 시작·중지·재시작

아래 명령은 이번 실습 VM에 설치된 **실제 유닛명**을 사용한다. 신규 구축 스크립트도 같은 유닛명을 사용한다. 실제 VM에는 자동 복구 유닛이 설치되어 있다. 신규 구축에서 복구 유닛을 따로 설치하지 않은 경우 5절의 `seed.py --register`로 고정 스냅샷을 등록한다. 네 번째 참조 VM은 이 절의 작업 대상에서 제외한다.

| VM | 운영 대상 | 정상 판정 |
| --- | --- | --- |
| Polaris VM (OL8) | `iceberg-dns`, `polaris-native`, `native-polaris-catalog-restore` | TCP 53 A 레코드, 새 Polaris의 HTTPS 443, 복구 로그의 스냅샷 |
| Object storage VM | `minio-native` | HTTPS 443의 `/minio/health/live`가 200 |
| DB서버 VM | 리스너 `LISTENER`, 인스턴스 `orcl`, PDB `ORCLPDB2` | PDB가 READ WRITE, 두 뷰가 각각 5행·합계 1500 |

**전체 시작 순서**는 Polaris VM의 DNS → Object storage VM의 MinIO → Polaris VM의 Polaris·카탈로그 복구 → DB서버 VM의 리스너·DB → SQL 검증이다. **전체 중지**는 실습 쿼리와 쓰기 작업을 끝낸 뒤 DB·리스너 → Polaris → MinIO → DNS 순서로 진행한다. 아래 각 블록에서 필요한 동작을 선택한다.

### 사설 DNS 운영

Polaris VM `aiagent`에서 `iceberg-dns`를 관리한다.

| 동작 | 실행 명령 |
| --- | --- |
| 시작 | `sudo systemctl start iceberg-dns` |
| 중지 | `sudo systemctl stop iceberg-dns` |
| 설정 검사 후 재시작 | `sudo /usr/sbin/dnsmasq --test --conf-file=/etc/iceberg-private-dns/dnsmasq.conf && sudo systemctl restart iceberg-dns` |

시작하거나 재시작한 뒤 Polaris VM에서 실행한다. Polaris 이름은 Polaris VM의 사설 IP로, 글로벌·리전 버킷 이름은 모두 Object storage VM의 사설 IP로 해석되어야 한다.

```bash
sudo systemctl is-active iceberg-dns
# 등록된 A 레코드마다 사설 DNS가 설정 파일과 같은 주소를 응답하는지 검사한다.
sudo awk -F'[=,]' '/^host-record=/ {print $2, $3}' /etc/iceberg-private-dns/dnsmasq.conf |
while read -r name expected; do
    actual=$(dig @10.0.123.24 +tcp +short "$name" A | sort -u)
    printf '%-58s %s (expected %s)\n' "$name" "$actual" "$expected"
    test "$actual" = "$expected" || exit 1
done
```

### 오브젝트 스토리지 서비스 운영

Object storage VM `ai-platform`에서 `minio-native`를 관리한다.

| 동작 | 실행 명령 |
| --- | --- |
| 시작 | `sudo systemctl start minio-native` |
| 중지 | `sudo systemctl stop minio-native` |
| 재시작 | `sudo systemctl restart minio-native` |

시작 후 Object storage VM에서 실제 저장소의 인증서 이름으로 점검한다. `-k` 없이 내부 CA와 TLS 서버 이름까지 검사한다.

```bash
sudo systemctl is-active minio-native
sudo ss -ltnp '( sport = :443 )'
sudo curl --noproxy '*' --cacert /home/opc/native-iceberg-poc/certs/native-poc-ca.crt --fail --silent --show-error \
  --output /dev/null --write-out 'MinIO HTTP %{http_code}\n' \
  https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com/minio/health/live
```

### Polaris 운영과 카탈로그 복구

Polaris VM `aiagent`에서 `polaris-native`와 `native-polaris-catalog-restore`를 관리한다.

| 동작 | 실행 명령 |
| --- | --- |
| 시작 | `sudo systemctl start polaris-native` |
| 중지 | `sudo systemctl stop polaris-native` |
| 재시작 | `sudo systemctl restart polaris-native` |

시작하면 복구 유닛도 기동되고, 중지하면 복구 유닛도 중지된다.

시작·재시작 뒤에는 JVM 상태와 **기존 테이블 복구**를 각각 확인한다. 복구 유닛이 기존 MinIO 메타데이터를 읽을 수 있으면 카탈로그·네임스페이스·테이블이 모두 HTTP 200이고 현재 스냅샷이 표시된다. MinIO를 뒤늦게 시작했다면 복구 유닛만 재실행할 수 있다.

```bash
sudo systemctl is-active polaris-native native-polaris-catalog-restore
sudo systemctl is-enabled polaris-native native-polaris-catalog-restore
sudo journalctl -u native-polaris-catalog-restore -b -n 15 --no-pager
pid=$(systemctl show polaris-native -p MainPID --value)
sudo nsenter -t "$pid" -m -r -- cat /etc/resolv.conf
sudo ss -ltnp '( sport = :443 )'
# 복구만 재시도할 때
sudo systemctl restart native-polaris-catalog-restore
```

이 복구 설정은 **이 실습의 고정된 5행 스냅샷 하나**를 대상으로 한다. 테이블을 갱신하는 환경에서는 재시작 전에 현재 커밋을 보존하도록 영속 카탈로그 또는 복구 절차를 갖춘다.

### Oracle 리스너와 데이터베이스 운영

DB서버 VM `db-26-2`에서 OS 계정 `oracle`로 단일 인스턴스와 리스너를 관리한다. 새 셸에서 아래 환경을 먼저 설정한다.

```bash
sudo -iu oracle
export ORACLE_SID=orcl
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export PATH="$ORACLE_HOME/bin:$PATH"
```

**시작**할 때는 중지된 리스너·인스턴스만 기동한다. 이 VM에서는 PDB의 OPEN 상태가 저장되어 있어 인스턴스 시작 시 함께 열린다.

```bash
lsnrctl start LISTENER
sqlplus / as sysdba <<'SQL'
WHENEVER SQLERROR EXIT FAILURE
STARTUP
SHOW PDBS
EXIT
SQL
```

`ORCLPDB2`가 MOUNTED이면 SYSDBA로 `ALTER PLUGGABLE DATABASE ORCLPDB2 OPEN;`을 실행한다. 리스너의 동적 등록을 즉시 요청하려면 `ALTER SYSTEM REGISTER;`를 사용한다.

**중지**는 점검 시간에 실행한다. `SHUTDOWN IMMEDIATE`는 이 인스턴스의 모든 PDB와 활성 세션에 영향을 준다.

```bash
sqlplus / as sysdba <<'SQL'
WHENEVER SQLERROR EXIT FAILURE
SHUTDOWN IMMEDIATE
EXIT
SQL
# DB가 정상 종료되었는지 확인한 뒤
lsnrctl stop LISTENER
```

**DB만 재시작**하려면 리스너가 동작하는 상태에서 아래를 실행한다. 리스너만 재시작할 때는 `lsnrctl stop LISTENER`와 `lsnrctl start LISTENER`를 차례로 실행한 뒤 동적 등록을 확인한다.

```bash
sqlplus / as sysdba <<'SQL'
WHENEVER SQLERROR EXIT FAILURE
SHUTDOWN IMMEDIATE
STARTUP
ALTER SYSTEM REGISTER;
SHOW PDBS
EXIT
SQL
lsnrctl services LISTENER
```

**최종 확인**은 DB서버 VM에서 실제 PDB 서비스명으로 `IBG_POC`로 직접 로그인해 실행한다. 비밀번호는 SQL*Plus 프롬프트에 입력한다.

```bash
export NLS_LANG=AMERICAN_AMERICA.AL32UTF8
sqlplus -L 'IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com'
```

```sql
SELECT SYS_CONTEXT('USERENV','SESSION_USER') AS login_user,
       SYS_CONTEXT('USERENV','CON_NAME') AS pdb FROM dual;
SELECT 'V_ACCESS_TEST' AS source_name, COUNT(*) AS row_count, SUM(quantity) AS qty
FROM v_access_test
UNION ALL
SELECT 'V_ACCESS_FILE', COUNT(*), SUM(quantity) FROM v_access_file;
SELECT status, COUNT(*) AS row_count, SUM(quantity) AS qty
FROM v_access_test GROUP BY status ORDER BY status;
```

두 뷰의 기대값은 각각 5행·1500이며 상태별 결과는 FAIL 2행·800, PASS 3행·700이다.
