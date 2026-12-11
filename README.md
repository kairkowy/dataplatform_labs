이 문서는 Oracle 26ai의 DBMS_CATALOG, DBMS_CLOUD 기능을 이용하여 Iceberg catalog와 Object Staoage의 파일을 연결하는 파이프라인 구성에 필요한 예제를 다룹니다

# 폐쇄망 Oracle 26ai와 MinIO Iceberg 구축 가이드

Oracle에서 현재 Iceberg 스냅샷을 조회하고, Iceberg 테이블과 개별 Parquet 파일을 각각 Oracle 뷰로 읽는 실습이다. DB서버 VM은 Polaris에서 카탈로그를 조회하고 Object storage VM의 MinIO에서 파일을 읽는다. **사설 DNS는 Oracle이 사용하는 두 S3 버킷 이름을 MinIO의 사설 IP로 해석한다.** [한 파일의 실제 요청 경로](#dns)

## 목적별 읽는 순서

| 목적 | 읽는 순서 | 확인할 결과 |
| --- | --- | --- |
| 새 환경 구축 | [서버와 포트](#topology) → [0. 오프라인 준비](#prepare) → [1. 사설 DNS 구성](#dns) → [2. TLS](#tls) → [3. 오브젝트 스토리지 서비스 구성](#minio) → [4. Polaris 구성](#polaris) → [5. 예제 데이터](#seed) | 두 버킷 이름이 같은 사설 IP로 해석되고 작성기가 `METADATA`와 `PARQUET_URI`를 출력한다. |
| Oracle 구성 및 조회 | [6. Oracle DB 서버 구성](#oracle) → [7. 카탈로그·파일 조회](#queries) → [8. 결과 확인](#result) | 직접 로그인한 `IBG_POC`에서 두 뷰가 각각 5행·합계 1500을 반환한다. |
| 기존 DB에서 바로 조회 | [SQL*Plus 접속과 기본 SELECT](#live-sql) | 두 뷰의 상세 행과 수량을 확인한다. |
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

1. **토큰 발급.** Oracle은 등록된 Polaris OAuth client ID와 secret으로 `POST https://polaris-443.native-iceberg.test/api/catalog/v1/oauth/tokens`를 호출한다. 이 PoC는 `grant_type=client_credentials`, `scope=PRINCIPAL_ROLE:ALL`을 사용한다. 사용할 값은 [Oracle 전용 Polaris 키 발급과 조회](#polaris-client-secret)에서 확인한다.
2. **카탈로그 조회.** Oracle은 발급된 access token을 Bearer 헤더에 넣고 `GET /api/catalog/v1/native_catalog/namespaces/NATIVE_POC/tables/ACCESS_TEST`를 호출해 현재 메타데이터 위치를 얻는다.
3. **파일 읽기.** Oracle은 `NATIVE_MINIO_CRED`로 서명한 요청을 버킷 호스트명으로 보낸다. 사설 DNS가 그 이름을 MinIO 사설 IP로 해석하며 JSON·Avro·Parquet는 Object storage VM에서 직접 읽는다.

[Credential 생성 코드](#code-credentials) · [마운트 SQL](#code-02-mount)

<a id="live-sql"></a>

## 이미 구성된 DB에서 바로 조회하기

DB서버 VM `db-26-2`의 OS 계정 `oracle`로 터미널을 연다. `@sql/…`로 파일을 실행하려면 저장소 루트에서 SQL*Plus를 시작한다.

```bash
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus /nolog
```

SQL*Plus의 `SQL>`에서 아래 명령을 실행하고 DB 비밀번호를 입력한다. 이미 DBA 세션을 열어 두었다면 같은 프롬프트에서 `CONNECT`부터 실행할 수 있다.

```sql
CONNECT IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
SHOW USER
SHOW CON_NAME
```

`USER is "IBG_POC"`, `CON_NAME = ORCLPDB2`가 접속 결과다. 아래에서 `SQL>` 문자는 입력하지 않는다.

검증 VM에는 두 뷰가 이미 있다. 다음 두 문장을 그대로 실행한다.

```sql
SELECT id, item_name, quantity, status FROM v_access_test ORDER BY id;
SELECT COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_file;
```

첫 쿼리는 5행, 두 번째는 `5 / 1500`을 반환한다. 상태별 합계까지 보려면 같은 세션에서 `@sql/06-query-views.sql`을 실행한다. [조회 SQL 전체](#code-06-query-views)

<a id="prepare"></a>

## 0. 오프라인 준비와 공통 값

기준은 Oracle Linux/RHEL 계열, systemd, NetworkManager, IPv4, 빈 실습용 서비스 호스트다. Oracle 엔진과 대상 PDB는 설치되어 있다고 가정한다. 같은 내부 시간원으로 서버 시각을 맞춘다. 인터넷에 연결된 준비 환경에서 배포본의 서명·체크섬을 검증해 내부 반입한다.

| 위치 | 준비할 파일·도구 |
| --- | --- |
| 세 서비스 VM | 이 저장소, Bash, `ip`, OpenSSL, 내부 CA 공개 인증서, DNS 확인용 `bind-utils` |
| DNS | `dnsmasq` RPM과 종속 패키지 |
| MinIO | OS·CPU에 맞는 승인된 `minio`, `mc` 실행 파일, 쓰기 가능한 데이터 볼륨 `/data/minio` |
| Polaris | Apache Polaris 1.6.0 binary tgz, JDK 21, Python 3.11+ 및 전이 의존성까지 받은 wheelhouse. 검증 환경의 `pyiceberg==0.12.0`, `pyarrow==26.0.1`, `requests` |
| DB | 해당 RU의 Oracle Home·SQL*Plus·orapki, Polaris 키 발급 실습용 curl·jq (오프라인 RPM) |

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

JVM 기동 후 인증 전 요청에 401이 오면 DNS·TLS와 REST 리스너를 통과한 것이다. 신규 설치에서 `/etc/polaris/polaris.env`를 처음 만들 때 `Polaris OAuth secret for principal root` 프롬프트에 관리자가 secret을 정해 입력한다. 예제는 신규 client ID로 `root`를 지정한다. 이 관리자 계정으로 [Oracle 전용 reader 키를 별도로 발급](#polaris-client-secret)한다. 스크립트는 서비스에 Java 21, Polaris VM 사설 IP의 HTTPS 443, 서버 인증서, realm `POLARIS`, MinIO 작성기 키를 설정한다.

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

작성기는 카탈로그·네임스페이스·테이블 생성 권한이 있는 Polaris 계정의 client ID와 secret을 사용한다. 7-1절에서 발급하는 Oracle 전용 키는 읽기 용도다.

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
client_id = getpass.getpass("Polaris OAuth client ID: ")
password = getpass.getpass("Polaris OAuth client secret: ")
writer_id = getpass.getpass("MinIO writer access key ID: ")
writer_key = getpass.getpass("MinIO writer secret key: ")
session = requests.Session()
session.trust_env = False
session.verify = ca
token = session.post(base + "/api/catalog/v1/oauth/tokens", auth=(client_id, password),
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
           "credential":f"{client_id}:{password}", "scope":"PRINCIPAL_ROLE:ALL",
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
<a id="src-dba"></a>

## 6. Oracle DB 서버 구성

DB서버 VM **`db-26-2`**에서 진행합니다. SQL*Plus에 접속한 뒤 각 단계의 SQL 블록을 위에서 아래로 실행합니다.

| 작업 | 실행 계정과 위치 | 확인할 결과 |
| --- | --- | --- |
| 패키지와 Wallet 확인 | `SYS AS SYSDBA` · `CDB$ROOT`와 `ORCLPDB2` | 세 패키지가 `VALID`이고 두 컨테이너의 Wallet 경로를 확인할 수 있습니다. |
| 실습 계정과 로그 디렉터리 구성 | `SYS AS SYSDBA` · `ORCLPDB2` | `IBG_POC`가 패키지를 실행하고 전용 디렉터리에 로그를 쓸 수 있습니다. |
| HTTPS 권한 구성 | `SYS AS SYSDBA` · 루트, 이어서 PDB | Polaris·MinIO 세 호스트에 대해 루트는 서비스 계정, PDB는 서비스 계정과 `IBG_POC`의 443 권한이 보입니다. |

이미 구성된 검증 VM에서 데이터를 읽으려면 [7절의 IBG_POC 접속](#queries)부터 진행합니다.

<a id="code-00-preflight"></a>

### 6-1. SYSDBA 접속과 패키지 확인

OS 계정 `oracle`의 셸에서 SQL*Plus를 시작합니다.

```bash
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus / as sysdba
```

`SQL>`에서 DB 버전과 `ORCLPDB2`의 열림 상태를 조회합니다. 이어서 각 컨테이너의 패키지 명세와 본문을 확인합니다.

```sql
SET LINESIZE 180 PAGESIZE 100
COLUMN container_name FORMAT A12
COLUMN owner FORMAT A20
COLUMN object_name FORMAT A16
COLUMN root_wallet FORMAT A50
COLUMN pdb_wallet FORMAT A50
ALTER SESSION SET CONTAINER = CDB$ROOT;
SHOW USER
SHOW CON_NAME
SELECT banner_full FROM v$version;
SELECT name, open_mode FROM v$pdbs WHERE name = 'ORCLPDB2';

-- 루트와 실습 PDB에서 세 패키지의 명세와 본문이 모두 VALID인지 확인한다.
SELECT c.name AS container_name, o.owner, o.object_name, o.object_type, o.status
FROM cdb_objects o JOIN v$containers c ON c.con_id = o.con_id
WHERE c.name IN ('CDB$ROOT', 'ORCLPDB2')
  AND o.object_name IN ('DBMS_CLOUD', 'DBMS_SHARE', 'DBMS_CATALOG')
  AND o.object_type IN ('PACKAGE', 'PACKAGE BODY')
ORDER BY c.name, o.object_name, o.object_type;

SELECT patch_id, status, action, action_time
FROM dba_registry_sqlpatch ORDER BY action_time DESC;
```

검증 환경에서 `ORCLPDB2`는 `READ WRITE`입니다. `DBMS_CLOUD`, `DBMS_SHARE`, `DBMS_CATALOG`의 `PACKAGE`와 `PACKAGE BODY`는 루트와 PDB에서 모두 `VALID`입니다. 세 패키지가 준비되어 있으면 다음 절로 이동합니다.

<a id="code-oracle-packages"></a>

**패키지가 없는 신규 실습 CDB에서만** 다음을 별도 Bash 셸에서 실행합니다. Oracle Home의 설치 프로그램이 여러 컨테이너에 적용되므로 파일별 설치 로그를 확인한 뒤 `OK`를 입력합니다. 설치가 끝나면 SQL*Plus로 돌아와 위 조회를 반복합니다. [Oracle DBMS_CLOUD 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/installing-dbms_cloud.html) · [Data Studio 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/data-studio-family-packages.html)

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

<a id="code-wallet"></a>

### 6-2. HTTPS Wallet과 외부 테이블 로그 디렉터리 준비

SYSDBA 세션에서 두 컨테이너의 `SSL_WALLET`과 실습 사용자 유무를 확인합니다.

```sql
SELECT property_value AS root_wallet FROM database_properties WHERE property_name = 'SSL_WALLET';
ALTER SESSION SET CONTAINER = ORCLPDB2;
SELECT property_value AS pdb_wallet FROM database_properties WHERE property_name = 'SSL_WALLET';
SELECT username FROM dba_users WHERE username = 'IBG_POC';
ALTER SESSION SET CONTAINER = CDB$ROOT;
```

검증 환경에서 `ROOT_WALLET`과 `PDB_WALLET`은 모두 `/home/oracle/wallets/ssl`입니다. Wallet에는 Polaris와 MinIO의 HTTPS 서버 인증서를 발급한 내부 CA가 있어야 합니다.

**OS 작업.** 별도 `oracle` 셸에서 로그 디렉터리를 준비하고 Wallet의 인증서 목록을 확인합니다. 새 환경에서는 아래 명령이 Wallet을 생성합니다.

```bash
install -d -m 0700 /home/oracle/iceberg-lab/external-logs
install -d -m 0700 /home/oracle/wallets/ssl
test -f /home/oracle/wallets/ssl/ewallet.p12 || orapki wallet create -wallet /home/oracle/wallets/ssl -auto_login
```

생성 명령이 비밀번호를 물으면 입력하고 셸 프롬프트로 돌아온 뒤 인증서 목록을 확인합니다.

```bash
orapki wallet display -wallet /home/oracle/wallets/ssl -summary
```

위 Wallet에 내부 CA가 없을 때 한 번 실행합니다. 기존 `SSL_WALLET`이 다른 경로라면 해당 Wallet의 인증서 목록을 확인하고 그 경로를 사용합니다.

```bash
orapki wallet add -wallet /home/oracle/wallets/ssl -trusted_cert -cert /home/oracle/native-iceberg-poc/certs/native-poc-ca.crt
```

**DB 작업.** SYSDBA의 `SQL>`로 돌아옵니다. `ROOT_WALLET`이 비어 있을 때만 다음을 실행합니다.

```sql
ALTER SESSION SET CONTAINER = CDB$ROOT;
SHOW CON_NAME
ALTER DATABASE PROPERTY SET SSL_WALLET = '/home/oracle/wallets/ssl';
SELECT property_name, property_value FROM database_properties WHERE property_name = 'SSL_WALLET';
```

`PDB_WALLET`이 비어 있을 때만 다음을 실행합니다.

```sql
ALTER SESSION SET CONTAINER = ORCLPDB2;
SHOW CON_NAME
ALTER DATABASE PROPERTY SET SSL_WALLET = '/home/oracle/wallets/ssl';
SELECT property_name, property_value FROM database_properties WHERE property_name = 'SSL_WALLET';
```

<a id="code-01-dba"></a>

### 6-3. ORCLPDB2의 실습 사용자와 권한 구성

SYSDBA 세션을 `ORCLPDB2`로 전환합니다.

```sql
ALTER SESSION SET CONTAINER = ORCLPDB2;
SHOW CON_NAME
SELECT username FROM dba_users WHERE username = 'IBG_POC';
```

**조회 결과가 0행일 때만** 아래 사용자 생성문과 `PASSWORD` 명령을 실행합니다. 새 비밀번호를 두 번 입력하고 `SQL>`가 다시 나타난 뒤 다음 블록으로 갑니다.

```sql
CREATE USER IBG_POC NO AUTHENTICATION DEFAULT TABLESPACE USERS QUOTA 100M ON USERS;
PASSWORD IBG_POC
```

`IBG_POC`가 외부 테이블과 뷰를 만들고 Oracle 패키지를 호출할 수 있도록 권한을 부여합니다.

```sql
GRANT CREATE SESSION, CREATE TABLE, CREATE VIEW, CREATE JOB TO IBG_POC;
GRANT ADPUSER TO IBG_POC;
GRANT EXECUTE ON C##CLOUD$SERVICE.DBMS_CLOUD TO IBG_POC;
GRANT EXECUTE ON C##ADP$SERVICE.DBMS_CATALOG TO IBG_POC;
GRANT EXECUTE ON C##ADP$SERVICE.DBMS_SHARE TO IBG_POC;
```

외부 테이블의 로그를 기록할 디렉터리 객체를 만들고 실제 경로를 확인합니다.

```sql
CREATE DIRECTORY IF NOT EXISTS ICEBERG_LAB_LOG AS '/home/oracle/iceberg-lab/external-logs';
SELECT directory_path FROM dba_directories WHERE directory_name = 'ICEBERG_LAB_LOG';
```

출력이 `/home/oracle/iceberg-lab/external-logs`이고 앞에서 준비한 로그 디렉터리와 일치하면 아래 권한을 부여합니다.

```sql
GRANT READ, WRITE ON DIRECTORY ICEBERG_LAB_LOG TO IBG_POC;
```

<a id="code-https-ace"></a>

### 6-4. 루트와 PDB의 HTTPS 권한 구성

Oracle이 접속하는 목적지는 **Polaris 이름 하나와 MinIO 버킷 이름 두 개**입니다. Oracle ACL의 권한명은 `HTTP`이고, 아래 SQL은 세 호스트의 TCP 443에 적용합니다. 일치하는 기존 ACE의 중복 권한은 Oracle이 건너뜁니다. [Oracle DBMS_NETWORK_ACL_ADMIN](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/DBMS_NETWORK_ACL_ADMIN.html)

#### CDB$ROOT · 공통 서비스 계정

같은 SYSDBA 세션에서 루트로 이동한 뒤 `C##CLOUD$SERVICE`에 세 호스트의 권한을 부여합니다.

```sql
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
ALTER SESSION SET CONTAINER = CDB$ROOT;
SHOW CON_NAME

BEGIN
  FOR target IN (
    SELECT column_value AS host FROM TABLE(SYS.ODCIVARCHAR2LIST(
      'polaris-443.native-iceberg.test',
      'iceberg-native-poc.s3.amazonaws.com',
      'iceberg-native-poc.s3.us-east-1.amazonaws.com'))
  ) LOOP
    DBMS_NETWORK_ACL_ADMIN.APPEND_HOST_ACE(
      host       => target.host,
      lower_port => 443,
      upper_port => 443,
      ace        => XS$ACE_TYPE(privilege_list => XS$NAME_LIST('http'),
                                principal_name => 'C##CLOUD$SERVICE',
                                principal_type => XS_ACL.PTYPE_DB));
  END LOOP;
END;
/
COMMIT;
```

루트에서 아래 쿼리를 실행하면 `C##CLOUD$SERVICE`에 대해 호스트별 한 행씩 **3행**이 나와야 합니다.

```sql
SELECT DISTINCT principal, host, lower_port, upper_port, privilege
FROM dba_host_aces
WHERE principal = 'C##CLOUD$SERVICE'
  AND lower_port = 443 AND upper_port = 443 AND privilege = 'HTTP' AND grant_type = 'GRANT'
  AND host IN ('polaris-443.native-iceberg.test',
               'iceberg-native-poc.s3.amazonaws.com',
               'iceberg-native-poc.s3.us-east-1.amazonaws.com')
ORDER BY principal, host;
```

#### ORCLPDB2 · 공통 서비스 계정과 IBG_POC

이번에는 `ORCLPDB2`로 전환합니다. 각 호스트에 대해 첫 패키지 호출이 `C##CLOUD$SERVICE`에, 두 번째 호출이 `IBG_POC`에 권한을 부여합니다.

```sql
ALTER SESSION SET CONTAINER = ORCLPDB2;
SHOW CON_NAME

BEGIN
  FOR target IN (
    SELECT column_value AS host FROM TABLE(SYS.ODCIVARCHAR2LIST(
      'polaris-443.native-iceberg.test',
      'iceberg-native-poc.s3.amazonaws.com',
      'iceberg-native-poc.s3.us-east-1.amazonaws.com'))
  ) LOOP
    DBMS_NETWORK_ACL_ADMIN.APPEND_HOST_ACE(
      host       => target.host,
      lower_port => 443,
      upper_port => 443,
      ace        => XS$ACE_TYPE(privilege_list => XS$NAME_LIST('http'),
                                principal_name => 'C##CLOUD$SERVICE',
                                principal_type => XS_ACL.PTYPE_DB));

    DBMS_NETWORK_ACL_ADMIN.APPEND_HOST_ACE(
      host       => target.host,
      lower_port => 443,
      upper_port => 443,
      ace        => XS$ACE_TYPE(privilege_list => XS$NAME_LIST('http'),
                                principal_name => 'IBG_POC',
                                principal_type => XS_ACL.PTYPE_DB));
  END LOOP;
END;
/
COMMIT;
```

PDB에서 아래 쿼리를 실행하면 계정별 세 호스트, 총 **6행**이 나와야 합니다. `LOWER_PORT`와 `UPPER_PORT`는 모두 `443`입니다.

```sql
SELECT DISTINCT principal, host, lower_port, upper_port, privilege
FROM dba_host_aces
WHERE principal IN ('C##CLOUD$SERVICE', 'IBG_POC')
  AND lower_port = 443 AND upper_port = 443 AND privilege = 'HTTP' AND grant_type = 'GRANT'
  AND host IN ('polaris-443.native-iceberg.test',
               'iceberg-native-poc.s3.amazonaws.com',
               'iceberg-native-poc.s3.us-east-1.amazonaws.com')
ORDER BY principal, host;
```

<a id="queries"></a>
<a id="src-sql"></a>

## 7. IBG_POC로 카탈로그 마운트와 파일 조회

이 절의 SQL은 모두 **DB서버 VM `db-26-2`에서 `IBG_POC`로 직접 로그인한 `ORCLPDB2` 세션**에서 실행합니다. 두 가지 조회 경로를 실습합니다.

| 조회하려는 대상 | 사용할 구문 |
| --- | --- |
| Polaris가 가리키는 현재 Iceberg 스냅샷 | 7-2의 `SELECT … FROM EXTERNAL` |
| 특정 스냅샷 또는 개별 Parquet 파일 | 7-3에서 외부 테이블과 뷰를 만든 뒤 일반 `SELECT` |

### 7-1. IBG_POC 접속, 자격 증명 등록과 카탈로그 마운트

6절의 SQL*Plus 세션에서 아래 접속 명령을 실행합니다. 새 OS 셸에서 시작할 때는 먼저 `sqlplus /nolog`를 실행합니다. DB 비밀번호를 물으면 입력하고 `SQL>`가 돌아올 때까지 기다립니다.

```sql
CONNECT IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
```

실행 계정과 PDB, 기존 자격 증명과 마운트를 확인합니다.

```sql
SHOW USER
SHOW CON_NAME

SELECT credential_name, enabled
FROM user_credentials
WHERE credential_name IN ('NATIVE_POLARIS_SERVICE_CRED', 'NATIVE_MINIO_CRED');

SELECT catalog_name, is_enabled
FROM user_mounted_catalogs
WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
```

`SHOW USER`는 `IBG_POC`, `SHOW CON_NAME`은 `ORCLPDB2`여야 합니다. 검증 VM처럼 **자격 증명 두 개와 마운트가 이미 활성화되어 있으면 [7-2](#snapshot)로 이동**합니다. 자격 증명만 준비되어 있다면 아래 [카탈로그 마운트](#code-02-mount)부터 진행합니다. 기존 DB에서 발급 절차만 연습하려면 아래 ①·②를 진행하고 새 키의 REST 조회 결과를 확인합니다.

<a id="code-credentials"></a>
<a id="polaris-client-secret"></a>

#### ① Oracle 전용 Polaris 키 발급

`oracle_iceberg_reader`는 이 실습에서 **새로 만들 Polaris principal의 이름**입니다. 관리자가 이 이름으로 principal을 생성하면 Polaris가 OAuth `clientId`와 `clientSecret`을 발급합니다. 이름과 발급된 `clientId`는 서로 다른 값입니다. [Apache Polaris 1.6 Management API](https://github.com/apache/polaris/blob/apache-polaris-1.6.0/spec/polaris-management-service.yml)

| 값 | 어디서 얻는가 | 어디에 사용하는가 |
| --- | --- | --- |
| 관리자 client ID와 secret | Polaris 구축자가 보관한 관리용 자격 증명 | 아래 발급·권한 부여 명령에서만 쓰는 관리자 Bearer 토큰을 받습니다. |
| Oracle 전용 `clientId`와 `clientSecret` | 아래 `POST /principals`의 생성 응답 | SQL*Plus의 `polaris_id`와 `polaris_secret`에 입력합니다. `DBMS_SHARE`가 이를 `NATIVE_POLARIS_SERVICE_CRED`에 등록합니다. |
| Oracle 전용 Bearer 토큰 | Polaris 토큰 엔드포인트가 위 두 값으로 발급 | Oracle이 `DBMS_CATALOG`의 카탈로그·테이블 조회를 인증합니다. SQL*Plus에서 직접 토큰을 입력할 필요는 없습니다. |
| MinIO 읽기 access key ID와 secret key | 3절에서 버킷 읽기 정책을 연결한 MinIO 계정 | `DBMS_CLOUD.CREATE_CREDENTIAL`로 `NATIVE_MINIO_CRED`에 등록합니다. Oracle이 MinIO의 객체를 읽을 때 S3 요청에 서명합니다. |

**준비.** 5절의 `native_catalog`와 `NATIVE_POC.ACCESS_TEST`가 있는 상태에서 시작합니다. DB서버 VM `db-26-2`의 **별도 Bash 터미널**에서 OS 계정 `oracle`로 진행합니다. 이 터미널의 `curl`과 `jq`를 사용합니다. SQL*Plus는 열어 둡니다. 모든 API 호출은 사설 DNS와 내부 CA로 Polaris HTTPS 443에 연결합니다.

```bash
set -o pipefail
umask 077
polaris_url=https://polaris-443.native-iceberg.test
https() {
    curl --fail --silent --show-error --noproxy '*' \
        --cacert /home/oracle/native-iceberg-poc/certs/native-poc-ca.crt "$@"
}
```

관리자 client ID를 입력합니다. **관리자 자격 증명**에는 4절에서 Polaris를 처음 구성할 때 보관한 값 또는 운영자가 제공한 발급 권한이 있는 계정을 사용합니다.

```bash
read -rp 'Polaris 관리자 client ID: ' admin_id
```

다음을 실행하면 `curl`이 관리자 secret을 숨겨 입력받습니다. 받은 관리자 토큰은 현재 셸의 `admin_token`에 보관됩니다.

```bash
admin_token=$(https --user "$admin_id" \
    -d 'grant_type=client_credentials&scope=PRINCIPAL_ROLE%3AALL' \
    "$polaris_url/api/catalog/v1/oauth/tokens" | jq -er '.access_token')
```

아래 함수는 관리 요청에 그 토큰과 `POLARIS` realm을 붙입니다. 이후 Bash 블록은 같은 터미널에서 순서대로 실행합니다.

```bash
manage() {
    local method=$1 path=$2
    shift 2
    printf 'Authorization: Bearer %s\n' "$admin_token" |
        https -H @- -H 'Polaris-Realm: POLARIS' -H 'Content-Type: application/json' \
            -X "$method" "$polaris_url/api/management/v1/$path" "$@"
}
```

**키 생성은 한 번만** 실행합니다. 생성 응답에는 secret이 포함되므로 `oracle`만 읽을 수 있는 새 디렉터리에 저장합니다. 같은 이름이 이미 있으면 기존 발급 파일을 사용하고 다음 단계에서 principal을 조회합니다.

```bash
key_dir=$(mktemp -d "$HOME/polaris-reader.XXXXXXXX") &&
key_file="$key_dir/oracle_iceberg_reader.json" &&
manage POST principals \
    -d '{"principal":{"name":"oracle_iceberg_reader"},"credentialRotationRequired":false}' \
    > "$key_file" &&
    jq -e '(.credentials.clientId | length) > 0 and (.credentials.clientSecret | length) > 0' \
        "$key_file" >/dev/null &&
    printf '발급 파일: %s\n' "$key_file"
```

출력된 경로를 기록하고 키 쌍을 조직의 비밀 저장소에 보관합니다. **나중에 API로 조회할 수 있는 값은 principal 이름과 client ID입니다.** 기존 secret은 보관한 발급 응답에서 확인합니다. secret을 분실했다면 관리자가 새 자격 증명을 발급하고 Oracle에 새 값을 등록해야 합니다. [Polaris의 principal 발급 및 조회](https://polaris.apache.org/guides/rest-api/#management-api-create-a-principal-and-grant-access)

#### ② 읽기 권한 연결과 발급 결과 조회

같은 관리자 세션에서 방금 만든 계정을 조회합니다. `clientId`가 발급 파일의 `credentials.clientId`와 같아야 합니다. 이 GET 응답에는 `clientSecret`이 없습니다.

```bash
manage GET principals/oracle_iceberg_reader | jq '{name, clientId}'
```

`oracle_reader_role`은 계정에 붙이는 **principal role**이고, `iceberg_reader`는 `native_catalog`의 읽기 권한을 담을 **catalog role**입니다. 아래 두 역할은 처음 한 번 만듭니다. 중간부터 다시 진행할 때는 이 실습에서 이미 만든 역할을 사용합니다.

```bash
manage POST principal-roles \
    -d '{"principalRole":{"name":"oracle_reader_role"}}'
manage POST catalogs/native_catalog/catalog-roles \
    -d '{"catalogRole":{"name":"iceberg_reader"}}'
```

카탈로그 설정·목록·메타데이터와 테이블을 읽을 수 있도록 `iceberg_reader`에 권한을 부여합니다. 범위는 `native_catalog` 전체입니다. 이어서 이 역할을 `oracle_reader_role`에, `oracle_reader_role`을 `oracle_iceberg_reader`에 연결합니다. MinIO의 버킷 읽기 정책은 3절에서 별도로 구성합니다.

```bash
(
    for privilege in CATALOG_READ_PROPERTIES NAMESPACE_LIST NAMESPACE_READ_PROPERTIES \
                     TABLE_LIST TABLE_READ_PROPERTIES TABLE_READ_DATA; do
        manage PUT catalogs/native_catalog/catalog-roles/iceberg_reader/grants \
            -d "{\"grant\":{\"type\":\"catalog\",\"privilege\":\"$privilege\"}}" || exit 1
    done
)
```

```bash
manage PUT principal-roles/oracle_reader_role/catalog-roles/native_catalog \
    -d '{"catalogRole":{"name":"iceberg_reader"}}'
manage PUT principals/oracle_iceberg_reader/principal-roles \
    -d '{"principalRole":{"name":"oracle_reader_role"}}'
```

다음 세 조회에서 principal role, catalog role, 부여한 권한을 차례로 확인합니다.

```bash
manage GET principals/oracle_iceberg_reader/principal-roles | jq -r '.roles[].name'
manage GET principal-roles/oracle_reader_role/catalog-roles/native_catalog | jq -r '.roles[].name'
manage GET catalogs/native_catalog/catalog-roles/iceberg_reader/grants | jq -r '.grants[].privilege'
```

**Oracle에 전달할 두 값**을 본인만 보는 터미널에서 아래처럼 각각 확인합니다. 새 터미널이라면 `key_file`에 ①에서 기록한 발급 파일의 절대 경로를 먼저 지정합니다.

```bash
# SQL*Plus의 polaris_id에 입력할 값
jq -er '.credentials.clientId' "$key_file"
```

```bash
# SQL*Plus의 polaris_secret에 입력할 값
jq -er '.credentials.clientSecret' "$key_file"
```

**새 키로 직접 검증합니다.** 아래 명령이 비밀번호를 물으면 방금 확인한 **Oracle 전용 secret**을 입력합니다. `PRINCIPAL_ROLE:ALL`은 이 principal에 연결한 역할을 활성화합니다. 이 토큰으로 테이블의 `metadata-location`이 출력되면 발급한 키와 읽기 권한이 함께 작동한 것입니다.

```bash
reader_token=$(https --user "$(jq -er '.credentials.clientId' "$key_file")" \
    -d 'grant_type=client_credentials&scope=PRINCIPAL_ROLE%3AALL' \
    "$polaris_url/api/catalog/v1/oauth/tokens" | jq -er '.access_token')
```

```bash
printf 'Authorization: Bearer %s\n' "$reader_token" |
    https -H @- -H 'Polaris-Realm: POLARIS' \
        "$polaris_url/api/catalog/v1/native_catalog/namespaces/NATIVE_POC/tables/ACCESS_TEST" |
    jq -er '."metadata-location"'
unset reader_token admin_token
```

이 PoC의 Polaris 메타스토어는 `in-memory`이고 기존 부팅 복구 대상은 카탈로그와 예제 테이블입니다. 새 principal과 역할을 계속 운영하려면 이를 보존하는 영속 메타스토어 또는 복구 절차를 준비합니다. 현재 구성에서 재시작으로 principal이 사라지면 키와 역할을 다시 만들고 Oracle 자격 증명도 갱신합니다.

#### ③ SQL*Plus에서 키 등록

**DB서버 VM `db-26-2`의 `IBG_POC@ORCLPDB2` SQL*Plus 세션으로 돌아옵니다.** 아래 입력은 신규 Oracle Credential을 만들 때 사용합니다. 다음 PL/SQL은 이미 있는 Credential을 유지하므로 발급 실습만으로 기존 마운트의 키가 바뀌지는 않습니다.

```sql
SET ECHO OFF
SET VERIFY OFF
SET HISTORY OFF
SET DEFINE ON
SPOOL OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
```

아래 명령은 한 블록씩 실행하고 `SQL>`가 돌아오면 다음 값을 입력합니다.

1. 발급 파일의 `credentials.clientId`를 입력합니다.

```sql
ACCEPT polaris_id CHAR PROMPT 'Polaris OAuth client ID: ' HIDE
```

2. 같은 발급 파일의 `credentials.clientSecret`을 입력합니다.

```sql
ACCEPT polaris_secret CHAR PROMPT 'Polaris OAuth client secret: ' HIDE
```

3. MinIO 읽기 계정의 access key ID를 입력합니다.

```sql
ACCEPT minio_id CHAR PROMPT 'MinIO read access key ID: ' HIDE
```

4. 같은 MinIO 계정의 secret key를 입력합니다.

```sql
ACCEPT minio_secret CHAR PROMPT 'MinIO read secret key: ' HIDE
```

네 값을 입력한 **같은 세션**에서 아래 블록을 실행합니다. 기존 자격 증명은 유지하고 누락된 항목을 생성합니다. 등록 후 SQL*Plus 입력 변수와 SQL 버퍼를 비웁니다.

```sql
DECLARE
  n NUMBER;
BEGIN
  IF SYS_CONTEXT('USERENV','SESSION_USER') <> 'IBG_POC'
     OR SYS_CONTEXT('USERENV','CON_NAME') <> 'ORCLPDB2'
     OR SYS_CONTEXT('USERENV','PROXY_USER') IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20003,'Connect directly as IBG_POC in ORCLPDB2');
  END IF;
  -- 카탈로그 인증에는 Polaris의 OAuth 클라이언트를 등록한다.
  SELECT COUNT(*) INTO n FROM user_credentials WHERE credential_name = 'NATIVE_POLARIS_SERVICE_CRED';
  IF n = 0 THEN
    DBMS_SHARE.CREATE_BEARER_TOKEN_CREDENTIAL(
      credential_name => 'NATIVE_POLARIS_SERVICE_CRED',
      token_endpoint  => 'https://polaris-443.native-iceberg.test/api/catalog/v1/oauth/tokens',
      client_id       => q'~&polaris_id~',
      client_secret   => q'~&polaris_secret~',
      token_scope     => 'PRINCIPAL_ROLE:ALL',
      token_refresh_rate => 59,
      grant_type      => 'client_credentials');
  END IF;
  -- 객체 읽기에는 MinIO의 읽기 전용 S3 키를 등록한다.
  SELECT COUNT(*) INTO n FROM user_credentials WHERE credential_name = 'NATIVE_MINIO_CRED';
  IF n = 0 THEN
    DBMS_CLOUD.CREATE_CREDENTIAL(
      credential_name => 'NATIVE_MINIO_CRED',
      username        => q'~&minio_id~',
      password        => q'~&minio_secret~');
  END IF;
END;
/
UNDEFINE polaris_id polaris_secret minio_id minio_secret
CLEAR BUFFER
```

등록 결과에서 아래 두 이름과 활성 상태를 확인합니다.

```sql
SELECT credential_name, enabled FROM user_credentials
WHERE credential_name IN ('NATIVE_POLARIS_SERVICE_CRED', 'NATIVE_MINIO_CRED');
```

<a id="code-02-mount"></a>

#### Iceberg REST 카탈로그 마운트

`catalog_credential`에는 Polaris 자격 증명을, `data_storage_credential`에는 MinIO 자격 증명을 지정합니다. 마운트 이름은 `MINIO_NATIVE_ONPREM`, Polaris 카탈로그 이름은 `native_catalog`입니다.

```sql
DECLARE
  n NUMBER;
BEGIN
  IF SYS_CONTEXT('USERENV','SESSION_USER') <> 'IBG_POC'
     OR SYS_CONTEXT('USERENV','CON_NAME') <> 'ORCLPDB2'
     OR SYS_CONTEXT('USERENV','PROXY_USER') IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20003,'Connect directly as IBG_POC in ORCLPDB2');
  END IF;
  SELECT COUNT(*) INTO n FROM user_mounted_catalogs WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
  IF n = 0 THEN
    -- Polaris에는 Bearer 토큰을, MinIO에는 S3 서명 키를 사용한다.
    DBMS_CATALOG.MOUNT_ICEBERG(
      catalog_name            => 'MINIO_NATIVE_ONPREM',
      endpoint                => 'https://polaris-443.native-iceberg.test/api/catalog/v1/native_catalog',
      catalog_credential      => 'NATIVE_POLARIS_SERVICE_CRED',
      data_storage_credential => 'NATIVE_MINIO_CRED',
      configuration           => SYS.JSON_OBJECT_T('{"bucketRegion":"us-east-1","namespaceSeparator":"%1F"}'),
      enabled                 => TRUE,
      catalog_type            => 'ICEBERG_POLARIS');
  END IF;
END;
/
```

마운트가 활성 상태이고 테이블 목록에 `NATIVE_POC / ACCESS_TEST`가 나오는지 확인합니다.

```sql
SELECT catalog_name, catalog_type, is_enabled FROM user_mounted_catalogs WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
SELECT owner, table_name FROM TABLE(DBMS_CATALOG.GET_TABLES('MINIO_NATIVE_ONPREM'));
```

<a id="snapshot"></a>
<a id="code-03-read-iceberg"></a>

### 7-2. 현재 Iceberg 스냅샷과 실제 데이터 조회

먼저 Polaris가 반환하는 현재 스냅샷 ID와 메타데이터 URI를 확인합니다.

```sql
SET LINESIZE 200 PAGESIZE 100
COLUMN item_name FORMAT A20
COLUMN status FORMAT A8
COLUMN snapshot_id FORMAT A22
COLUMN metadata_uri FORMAT A155
SELECT JSON_VALUE(metadata, '$.tableDetails.metadataDetails.metadata."current-snapshot-id"') AS snapshot_id,
       JSON_VALUE(metadata, '$.tableDetails.metadataLocationURL') AS metadata_uri
FROM TABLE(DBMS_CATALOG.GET_TABLES(catalog_name => 'MINIO_NATIVE_ONPREM',
           schema_name => 'NATIVE_POC', table_name => 'ACCESS_TEST', column_flags => 8));
```

검증 데이터의 스냅샷 ID는 `6552623031202295028`이고, 메타데이터 URI의 호스트는 `iceberg-native-poc.s3.us-east-1.amazonaws.com`입니다. 사설 DNS가 이 이름을 MinIO의 사설 IP `10.0.163.202`로 해석합니다.

다음 일반 `SELECT`는 카탈로그의 현재 스냅샷에서 실제 행을 읽습니다. 이 시점에 Oracle 뷰를 만들 필요는 없습니다.

```sql
SELECT t.id, t.item_name, t.quantity, t.status
FROM EXTERNAL (
("ID" NUMBER(20),"ITEM_NAME" VARCHAR2(4000 BYTE),"QUANTITY" NUMBER(20),"STATUS" VARCHAR2(4000 BYTE))
  TYPE ORACLE_BIGDATA
  ACCESS PARAMETERS
  (
com.oracle.bigdata.credential.schema="IBG_POC"
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.access_protocol=iceberg
com.oracle.bigdata.access_protocol.config='{"iceberg_catalog_type":"polaris","rest_catalog_endpoint":"https://polaris-443.native-iceberg.test/api/catalog","rest_catalog_prefix":"native_catalog","table_path":["NATIVE_POC","ACCESS_TEST"],"rest_authentication":{"rest_auth_cred":"NATIVE_POLARIS_SERVICE_CRED"}}'
com.oracle.bigdata.fileformat=parquet
  )
  LOCATION ('iceberg:')
  REJECT LIMIT UNLIMITED) t
ORDER BY t.id;
```

검증 환경의 조회 결과입니다.

```text
ID  ITEM_NAME     QUANTITY  STATUS
 1  ENGINE             100  PASS
 2  SENSOR             200  PASS
 3  RADAR              300  FAIL
 4  ANTENNA            400  PASS
 5  CONTROL_UNIT       500  FAIL
```

다른 Iceberg 테이블을 연결할 때는 아래 함수에 카탈로그·네임스페이스·테이블 이름을 넣어 해당 테이블의 `SELECT` 정의를 확인할 수 있습니다.

```sql
SET LONG 100000 LONGCHUNKSIZE 100000 LINESIZE 32767
SELECT DBMS_CATALOG.GENERATE_TABLE_SELECT('MINIO_NATIVE_ONPREM', 'NATIVE_POC', 'ACCESS_TEST')
       AS generated_sql FROM dual;
```

<a id="views"></a>

### 7-3. MinIO 객체를 외부 테이블과 Oracle 뷰로 연결

`IBG_POC`의 기존 객체를 먼저 확인합니다.

```sql
SELECT object_name, object_type, status
FROM user_objects
WHERE object_name IN ('XT_ACCESS_ICEBERG', 'V_ACCESS_TEST', 'XT_ACCESS_FILE', 'V_ACCESS_FILE')
ORDER BY object_name;
```

검증 VM에는 네 객체가 이미 있습니다. 이 경우 바로 [두 뷰 조회](#check-lab-views)로 이동합니다. 신규 환경에서는 아래 순서로 생성합니다. 일부만 존재하면 메타데이터 주소를 먼저 읽고, 누락된 객체의 `CREATE` 문만 실행합니다.

<a id="code-04-objects-and-views"></a>

#### 메타데이터 객체 읽기

먼저 현재 메타데이터 URI를 구합니다. `COLUMN … NEW_VALUE`는 조회값을 같은 SQL*Plus 세션의 `metadata_uri`에 저장합니다. 결과가 1행이고 주소가 이번 버킷의 `…/metadata/…metadata.json`인지 확인합니다.

```sql
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
SET DEFINE ON
SET VERIFY OFF
SHOW CON_NAME
-- 이번 스냅샷의 실제 메타데이터 주소를 받아 다음 SELECT와 CREATE TABLE에 사용한다.
DEFINE metadata_uri = MISSING_METADATA
COLUMN metadata_uri NEW_VALUE metadata_uri
SELECT metadata_uri
FROM (
  SELECT JSON_VALUE(metadata, '$.tableDetails.metadataLocationURL') AS metadata_uri
  FROM TABLE(DBMS_CATALOG.GET_TABLES(catalog_name => 'MINIO_NATIVE_ONPREM',
           schema_name => 'NATIVE_POC', table_name => 'ACCESS_TEST', column_flags => 8))
)
WHERE REGEXP_LIKE(metadata_uri,
  '^https://iceberg-native-poc[.]s3[.]us-east-1[.]amazonaws[.]com/iceberg/NATIVE_POC/ACCESS_TEST/metadata/[[:alnum:]_.-]+[.]metadata[.]json$', 'c');
```

저장한 주소로 `DBMS_CLOUD.GET_OBJECT`를 호출하여 MinIO에서 객체 본문을 읽습니다. 검증 데이터에서는 `METADATA_BYTES = 1757`과 7-2에서 확인한 스냅샷 ID가 나옵니다.

```sql
SELECT LENGTH(metadata_blob) AS metadata_bytes,
       JSON_VALUE(metadata_blob, '$."current-snapshot-id"') AS snapshot_id
FROM (SELECT DBMS_CLOUD.GET_OBJECT(
        credential_name => 'NATIVE_MINIO_CRED', object_uri => '&metadata_uri') AS metadata_blob FROM dual);
```

#### Iceberg 스냅샷을 뷰로 연결

같은 세션에서 아래 두 문장을 차례로 실행합니다. `XT_ACCESS_ICEBERG`는 방금 확인한 메타데이터 파일을 사용하므로 생성 시 지정한 스냅샷에 고정됩니다.

```sql
CREATE TABLE XT_ACCESS_ICEBERG (
  id NUMBER(20), item_name VARCHAR2(4000 BYTE), quantity NUMBER(20), status VARCHAR2(4000 BYTE)
) ORGANIZATION EXTERNAL (
  TYPE ORACLE_BIGDATA DEFAULT DIRECTORY ICEBERG_LAB_LOG
  ACCESS PARAMETERS (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
com.oracle.bigdata.access_protocol=iceberg
  )
  LOCATION ('iceberg:&metadata_uri')
);
```

```sql
CREATE VIEW V_ACCESS_TEST AS SELECT id, item_name, quantity, status FROM XT_ACCESS_ICEBERG;
UNDEFINE metadata_uri
COLUMN metadata_uri CLEAR
```

#### Parquet 파일 한 개를 뷰로 연결

아래 `LOCATION`은 검증에 사용한 실제 Parquet 파일입니다. 5절에서 새 데이터를 만들었다면 `seed.py`가 출력한 `PARQUET_URI`로 이 한 줄을 바꿉니다.

```sql
CREATE TABLE XT_ACCESS_FILE (
  id NUMBER(20), item_name VARCHAR2(4000 BYTE), quantity NUMBER(20), status VARCHAR2(4000 BYTE)
) ORGANIZATION EXTERNAL (
  TYPE ORACLE_BIGDATA DEFAULT DIRECTORY ICEBERG_LAB_LOG
  ACCESS PARAMETERS (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
  )
  LOCATION ('https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet')
);
```

```sql
CREATE VIEW V_ACCESS_FILE AS SELECT id, item_name, quantity, status FROM XT_ACCESS_FILE;
```

<a id="check-lab-views"></a>

#### 두 뷰 조회

아래 쿼리는 스냅샷 뷰와 단일 파일 뷰를 각각 읽습니다.

```sql
SELECT 'V_ACCESS_TEST' AS view_name, COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_test
UNION ALL
SELECT 'V_ACCESS_FILE', COUNT(*), SUM(quantity) FROM v_access_file;
```

검증 데이터의 결과입니다. 이 실습의 스냅샷은 Parquet 파일 한 개에 5행이 들어 있어 두 결과가 같습니다.

```text
VIEW_NAME       ROW_COUNT  TOTAL_QUANTITY
V_ACCESS_TEST           5            1500
V_ACCESS_FILE           5            1500
```

<a id="result"></a>

## 8. 뷰 조회 결과와 장애 진단

`ORCLPDB2`의 `IBG_POC`에서 다음 스크립트 하나로 상세 행, 상태별 수량, 두 뷰의 합계를 조회한다. `@` 명령 또는 아래 원문의 일반 `SELECT`를 사용한다.

```sql
@sql/06-query-views.sql
```

<a id="code-06-query-views"></a>

#### 상세 행과 상태별·뷰별 집계 · `sql/06-query-views.sql`

```sql
-- DB서버에서 ORCLPDB2의 IBG_POC로 접속한 뒤 실행한다.
SHOW USER
SHOW CON_NAME
SET LINESIZE 160 PAGESIZE 100
COLUMN item_name FORMAT A20
COLUMN status FORMAT A8
-- Iceberg 스냅샷 뷰의 상세 행과 상태별 수량을 조회한다.
SELECT id, item_name, quantity, status FROM v_access_test ORDER BY id;
SELECT status, COUNT(*) AS row_count, SUM(quantity) AS total_quantity
FROM v_access_test GROUP BY status ORDER BY status;
-- 스냅샷 전체와 개별 Parquet 파일을 각각 읽어 건수와 수량을 확인한다.
SELECT 'V_ACCESS_TEST' AS view_name, COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_test
UNION ALL
SELECT 'V_ACCESS_FILE', COUNT(*), SUM(quantity) FROM v_access_file;
```

`V_ACCESS_TEST`와 `V_ACCESS_FILE` 모두 5행·수량 1,500이다. 상태별 집계는 `PASS 3행 / 700`, `FAIL 2행 / 800`이다.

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

## 선택 구성 · DATA_PUMP_DIR

앞에서 만든 두 외부 테이블은 `ICEBERG_LAB_LOG`를 쓴다. `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`의 기본 디렉터리를 사용하는 경우에만 이 절을 진행한다. 새 OS 셸에서 `oracle`로 SQL*Plus를 연다.

```bash
sqlplus / as sysdba
```

`SQL>`에서 다음을 실행한다. 스크립트는 `ORCLPDB2`로 이동해 경로와 권한만 조회한다.

```sql
@sql/05-data-pump-dir.sql
```

<a id="code-05-data-pump-dir"></a>

#### PDB의 기본 디렉터리와 권한 확인 · `sql/05-data-pump-dir.sql`

```sql
-- SYSDBA 세션에서 ORCLPDB2의 기존 디렉터리와 권한을 확인한다.
SET LINESIZE 160 PAGESIZE 100
COLUMN directory_name FORMAT A18
COLUMN directory_path FORMAT A85
ALTER SESSION SET CONTAINER = ORCLPDB2;
SHOW CON_NAME
SELECT directory_name, directory_path FROM dba_directories WHERE directory_name = 'DATA_PUMP_DIR';
SELECT grantee, privilege FROM dba_tab_privs
WHERE type = 'DIRECTORY' AND table_name = 'DATA_PUMP_DIR' AND grantee = 'IBG_POC'
ORDER BY privilege;

-- 신규 PDB에 객체가 없으면 OS 디렉터리를 준비하고 다음 CREATE 문을 실행한다. 아래 경로는 검증 PDB의 값이다.
-- CREATE DIRECTORY DATA_PUMP_DIR AS '/home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051';
-- 기존 경로의 사용 목적을 확인한 뒤 이 권한이 필요한 경우에만 실행한다.
-- GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
```

검증 PDB에는 `DATA_PUMP_DIR`이 이미 있다. 새 PDB에서 조회 결과가 0행일 때는 먼저 OS 디렉터리를 준비한다. 아래 DDL의 경로는 검증용 `ORCLPDB2`의 실제 경로이며 새 PDB에서는 그 PDB에 준비한 경로를 쓴다. [Oracle CREATE DIRECTORY](https://docs.oracle.com/en/database/oracle/oracle-database/26/sqlrf/CREATE-DIRECTORY.html)

```sql
-- 디렉터리 객체가 없는 경우에만 실행
CREATE DIRECTORY DATA_PUMP_DIR AS '/home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051';
```

기본 디렉터리의 기존 파일 용도를 확인하고, `IBG_POC`에 읽기·쓰기를 허용할 때 실행한다.

```sql
GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
@sql/05-data-pump-dir.sql
```

이제 `SQL>`에서 다시 `IBG_POC`로 접속한다. `XT_CLOUD_FILE`은 이 선택 예제에서 한 번 생성하는 테이블이다.

```sql
CONNECT IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
SHOW USER
SHOW CON_NAME

BEGIN
  DBMS_CLOUD.CREATE_EXTERNAL_TABLE(
    table_name      => 'XT_CLOUD_FILE',
    credential_name => 'NATIVE_MINIO_CRED',
    file_uri_list   => 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet',
    format          => '{"type":"parquet"}');
END;
/
SELECT COUNT(*) AS file_rows, SUM(quantity) AS quantity FROM xt_cloud_file;
```

<a id="sources"></a>

## 파일별 코드 위치

| 구성 단계 | README의 해당 코드 |
| --- | --- |
| 공통 설정 | [lab.env.example](#code-lab-env) · [common.sh](#code-common) |
| 사설 DNS·TLS | [dns.sh](#code-dns) · [resolver.sh](#code-resolver) · [tls-csr.sh](#code-tls-csr) · [check-dns-tls.sh](#code-check-dns-tls) |
| MinIO·Polaris·예제 데이터 | [services.sh](#code-services) · [storage.sh](#code-storage) · [seed.py](#code-seed) |
| DBA 설정 | [00-preflight.sql](#code-00-preflight) · [oracle-packages.sh](#code-oracle-packages) · [01-dba.sql](#code-01-dba) · [wallet.sql](#code-wallet) · [https-ace.sql](#code-https-ace) · [05-data-pump-dir.sql](#code-05-data-pump-dir) |
| 카탈로그·외부 테이블·뷰 | [credentials.sql](#code-credentials) · [02-mount.sql](#code-02-mount) · [03-read-iceberg.sql](#code-03-read-iceberg) · [04-objects-and-views.sql](#code-04-objects-and-views) · [06-query-views.sql](#code-06-query-views) |

### 기존 Python 자동화용 자격 증명 예제

앞의 SQL*Plus 실습은 `credentials.sql`로 완료된다. 기존 Python 자동화에서 바인드 변수를 사용하는 경우의 소스도 제공한다.

<a id="code-python-credentials"></a>

#### Python 바인드 입력 예제 · `scripts/credentials.py`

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
              client_id=>:client_id,client_secret=>:secret,token_scope=>'PRINCIPAL_ROLE:ALL',
              token_refresh_rate=>59,grant_type=>'client_credentials'); end;""",
              client_id=getpass.getpass("Polaris OAuth client ID: "),
              secret=getpass.getpass("Polaris OAuth client secret: "))
        if "NATIVE_MINIO_CRED" not in existing:
            c.execute("""begin dbms_cloud.create_credential(credential_name=>'NATIVE_MINIO_CRED',
              username=>:access_id,password=>:secret); end;""", access_id=getpass.getpass("MinIO read access key ID: "),
              secret=getpass.getpass("MinIO read secret key: "))
        c.execute("select credential_name,enabled from user_credentials where credential_name in ('NATIVE_POLARIS_SERVICE_CRED','NATIVE_MINIO_CRED')")
        print(c.fetchall())
```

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

**시작**할 때는 OS 셸에서 리스너를 올리고 SYSDBA로 접속한다.

```bash
lsnrctl start LISTENER
sqlplus / as sysdba
```

`SQL>`에서 중지된 인스턴스를 기동한다. 검증 VM에는 PDB의 열림 상태가 저장되어 있다.

```sql
STARTUP
SHOW PDBS
```

`ORCLPDB2`가 `MOUNTED`이면 `ALTER PLUGGABLE DATABASE ORCLPDB2 OPEN;`을 실행한다. 리스너에 서비스를 즉시 등록하려면 `ALTER SYSTEM REGISTER;`를 실행한다.

**중지**할 때는 OS 셸에서 `sqlplus / as sysdba`로 접속한 뒤 다음을 실행한다. `SHUTDOWN IMMEDIATE`는 이 인스턴스의 모든 PDB와 활성 세션에 적용된다.

```sql
SHUTDOWN IMMEDIATE
EXIT
```

종료 후 OS 셸에서 리스너를 중지한다.

```bash
lsnrctl stop LISTENER
```

**DB만 재시작**할 때는 리스너를 실행 중인 상태로 두고 `sqlplus / as sysdba`의 `SQL>`에서 다음을 실행한다.

```sql
SHUTDOWN IMMEDIATE
STARTUP
ALTER SYSTEM REGISTER;
SHOW PDBS
```

리스너만 재시작하려면 OS 셸에서 `lsnrctl stop LISTENER`, `lsnrctl start LISTENER`, `lsnrctl services LISTENER` 순서로 실행한다.

**최종 확인**은 SQL*Plus에서 `IBG_POC`로 전환해 실행한다.

```sql
CONNECT IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
SHOW CON_NAME
SELECT COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_test;
SELECT COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_file;
```

`CON_NAME`은 `ORCLPDB2`이며 두 뷰 모두 5행·수량 1,500이다.
