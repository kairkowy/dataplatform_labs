이 문서는 Oracle 26ai의 DBMS_CATALOG, DBMS_CLOUD 기능을 이용하여 Iceberg catalog와 Object Staoage의 파일을 연결하는 파이프라인 구성에 필요한 예제를 다룹니다

# 폐쇄망 Oracle 26ai와 MinIO Iceberg 구축 가이드

**원천 파일 예제**는 [데이터 준비](#inventory-data) → [파이프라인 구성](#inventory-pipelines) → [조회](#inventory-query) 순서다. 주문 30건씩 담은 원천 파일 5개를 MinIO에 업로드하고, 파일당 한 행을 Iceberg에 적재한다. Oracle에서 이 목록을 조회한 뒤, 선택한 CSV 안의 주문을 SQL로 읽는다.

| 파이프라인 | 담당 컴포넌트 | 결과 |
| --- | --- | --- |
| [Iceberg 테이블 → Polaris 카탈로그 등록](#inventory-commit) | `ai-platform`의 **PyIceberg 0.12.0**이 파일 목록을 Iceberg에 적재하고 Polaris REST로 커밋 | `NATIVE_POC.FILE_INVENTORY`의 스냅샷 |
| [Polaris 카탈로그 → Oracle 파일 목록 조회](#inventory-mount) | Oracle `DBMS_CATALOG`가 마운트한 Polaris 테이블 조회 | `V_FILE_INVENTORY`에서 파일명·크기·URI 확인 |
| [MinIO 원천 파일 → Oracle CSV 본문 조회](#inventory-csv) | Oracle `DBMS_CLOUD`가 목록에서 얻은 URI로 MinIO 직접 읽기 | `XT_INVENTORY_CSV`에서 주문 행 조회 |

<a id="prepare"></a>

### 실습 순서

| 단계 | 실행 순서 | 완료 기준 |
| --- | --- | --- |
| 1~4. 기반 구성 | [MinIO 설치](#minio) → [Polaris 설치](#polaris) → [TLS 인증서](#tls) → [사설 DNS와 HTTPS 기동](#dns) | DB에서 Polaris와 두 S3 버킷 이름을 사설 IP로 해석하고 HTTPS 443 연결 검증 |
| 5. 데이터 준비 | [MinIO Reader·Writer](#storage-keys) → [버킷 생성](#bucket) → [원천 파일 생성](#source-files) → [업로드](#source-upload) | MinIO에 CSV 3개와 Parquet 2개 저장 |
| 6. 파이프라인 구성 | [PyIceberg 적재와 Polaris 커밋](#inventory-commit) → [Oracle 카탈로그 마운트와 파일 목록 뷰](#inventory-mount) → [선택한 CSV 연결](#inventory-csv) | SQL*Plus에서 파일 목록 뷰와 CSV 외부 테이블 생성 |
| 7. 조회 | [파일 목록 → 선택한 CSV의 주문](#inventory-query) | 파일 5개, 선택한 CSV의 주문 30건·수량 합계 145 |
| 추가 실습 | [ACCESS_TEST 샘플데이터 준비와 조회](#access-test-lab) | 장비 수량 데이터 5행, 수량 합계 1,500 |
| 8. 운영 | [서비스 시작·중지·재시작](#operations) | 재시작 후 카탈로그와 SQL 조회 확인 |

명령과 SQL은 본문에서 직접 실행할 수 있다. 참고용 파일은 [scripts](scripts/)와 [sql](sql/)에 있다.

<a id="topology"></a>

### 서버 배치와 필요한 포트

세 VM이 서비스를 실행한다. Polaris VM의 DNS와 카탈로그는 같은 사설 IP에서 서로 다른 포트를 사용한다. 네 번째 VM은 검증 경로 밖의 참조 환경이다.

| 서버 | 실제 서비스 주소 | 설치할 구성 요소 |
| --- | --- | --- |
| DB서버 VM (`db-26-2`) · Oracle DB | `db-26-2.subnet0lab23ai.labswoko.oraclevcn.com / 10.0.19.2` | Oracle AI Database 26ai, SQL*Plus, DBMS_CLOUD, Data Studio의 DBMS_CATALOG·DBMS_SHARE, 아웃바운드 TLS Wallet |
| Polaris VM (`aiagent`) · 사설 DNS | `dns.native-iceberg.test / 10.0.123.24` | dnsmasq와 내부 A 레코드. 외부 포워더 없음 |
| Polaris VM · Polaris | `polaris-443.native-iceberg.test / 10.0.123.24` | Apache Polaris 1.6.0, JDK 21, TLS, 예제 데이터 작성용 Python |
| Object storage VM (`ai-platform`) · MinIO | `ai-platform.subnet0lab23ai.labswoko.oraclevcn.com / 10.0.163.202` | MinIO 서버·mc, 버킷, S3 읽기·쓰기 정책, TLS, 파일 목록용 PyIceberg 적재기 |

![서비스 VM 3대와 참조 VM 1대. Oracle DB와 Polaris의 사설 DNS 조회, REST와 MinIO S3 요청의 프로토콜·URI](docs/architecture.svg)

| 출발지 | 목적지 | 사전에 허용할 포트 |
| --- | --- | --- |
| DB·Polaris·MinIO 관리 클라이언트 | 사설 DNS | TCP 53. 이 가이드의 glibc는 `use-vc` 사용. UDP를 사용하는 클라이언트에는 UDP 53도 허용 |
| DB | Polaris 사설 IP | TCP 443, OAuth 토큰과 카탈로그 조회 |
| DB | MinIO 사설 IP | TCP 443, 버킷 탐색과 객체 읽기 |
| Object storage VM의 PyIceberg 적재기 | Polaris 사설 IP | TCP 443, OAuth 토큰과 Iceberg REST 커밋 |
| Polaris VM의 카탈로그 서비스·예제 작성기 | MinIO 사설 IP | TCP 443, 메타데이터와 데이터 읽기·쓰기 |
| SQL 클라이언트 | Oracle PDB 리스너 | DB서버 VM에서 로컬 접속하는 예제. 외부 클라이언트 사용 시 그 출발지에서만 실제 DB 리스너 포트를 허용 |

세 서비스 VM은 각각 기본 NIC와 사설 IP 하나를 사용한다. 각 서버의 OS 방화벽과 네트워크 방화벽에 위 출발지·목적지를 함께 적용한다. 데이터 경로에는 마운트 URI의 기본 HTTPS 포트 443을 사용한다.

<a id="authentication"></a>

### Oracle의 두 HTTPS 인증 경로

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
2. **카탈로그 조회.** Oracle은 발급된 access token을 Bearer 헤더에 넣고 `GET /api/catalog/v1/native_catalog/namespaces/NATIVE_POC/tables/FILE_INVENTORY`를 호출해 현재 메타데이터 위치를 얻는다.
3. **파일 읽기.** Oracle은 `NATIVE_MINIO_CRED`로 서명한 요청을 버킷 호스트명으로 보낸다. 사설 DNS가 그 이름을 MinIO 사설 IP로 해석하며 JSON·Avro·Parquet는 Object storage VM에서 직접 읽는다.

[Credential 생성 코드](#code-credentials) · [마운트 SQL](#code-02-mount)

### 폐쇄망 반입 준비

기준은 Oracle Linux/RHEL 계열, systemd, NetworkManager, IPv4, 빈 실습용 서비스 호스트다. Oracle 엔진과 대상 PDB는 설치되어 있다고 가정한다. 같은 내부 시간원으로 서버 시각을 맞춘다. 인터넷에 연결된 준비 환경에서 배포본의 서명·체크섬을 검증해 내부 반입한다.

| 위치 | 준비할 파일·도구 |
| --- | --- |
| 세 서비스 VM | Bash, `ip`, OpenSSL, 내부 CA 공개 인증서, DNS 확인용 `bind-utils` |
| DNS | `dnsmasq` RPM과 종속 패키지 |
| MinIO | OS·CPU에 맞는 승인된 `minio`, `mc` 실행 파일, 쓰기 가능한 데이터 볼륨 `/data/minio`, 파일 목록 적재용 Python 3.12와 오프라인 wheelhouse(PyIceberg·PyArrow·boto3·requests와 의존성) |
| Polaris | Apache Polaris 1.6.0 binary tgz, JDK 21, Python 3.11+ 및 전이 의존성까지 받은 wheelhouse. 검증 환경의 `pyiceberg==0.12.0`, `pyarrow==26.0.1`, `requests` |
| DB | 해당 RU의 Oracle Home·SQL*Plus·orapki, Polaris 키 발급 실습용 curl·jq (오프라인 RPM) |

Polaris 배포본과 MinIO 도메인 설정은 프로젝트 문서를 기준으로 확인할 수 있다. [Polaris 1.6.0 배포본](https://polaris.apache.org/downloads/1.6.0/) · [MinIO 서버 설정](https://github.com/minio/minio/blob/master/docs/config/README.md)

<a id="minio"></a>

## 1. 오브젝트 스토리지 구성 (MinIO)

**구성 서버**　Object storage VM `ai-platform` (Aiplatform) · 공인 IP `***.***.***.***` · 내부 IP `10.0.163.202`.

### 1-1. 오프라인 설치와 HTTPS 서비스 준비

<a id="minio-status"></a>

#### MinIO 서비스 실행 상태 확인

`ai-platform`에서 root 셸을 열고 MinIO 실행 상태와 유닛 설정 경로를 확인한다. 이미 root로 접속했다면 `systemctl is-active`부터 실행한다.

```bash
sudo -i
systemctl is-active minio-native.service
systemctl show minio-native.service -p LoadState -p ActiveState -p FragmentPath -p EnvironmentFiles
pgrep -x minio
```

| 확인한 상태 | 다음 작업 |
| --- | --- |
| `active` | MinIO가 실행 중이다. [기존 관리자 ID 조회](#minio-admin)로 이동한다. HTTPS 요청을 받을 준비가 됐는지는 [4-3의 준비 상태 조회](#minio-ready)에서 `200` 응답으로 확인한다. |
| `LoadState=loaded`이고 `inactive` 또는 `failed` | 유닛이 등록되어 있다. `systemctl status minio-native.service --no-pager`로 상태를 확인한다. 첫 기동은 TLS와 사설 DNS 준비 후 [4-3](#transport), 기존 서비스의 기동·재시작은 [서비스 운영](#operations)을 따른다. |
| `LoadState=not-found`인데 `pgrep`에 PID가 보인다 | 다른 방식으로 실행 중인 MinIO가 있다. 기존 서비스의 구성과 관리자 정보를 확인한다. |
| 신규 VM에서 `LoadState=not-found`이고 `pgrep` 출력이 없다 | 아래 설치부터 진행한다. |

#### MinIO 바이너리와 데이터 디렉터리 준비

신규 서버에 검증한 바이너리와 RPM을 `/srv/offline`으로 반입하고 데이터 볼륨을 준비한다.

```bash
# 외부 패키지 저장소를 끄고 반입한 로컬 RPM을 설치한다.
dnf --disablerepo='*' install /srv/offline/rpms/minio/*.rpm
install -m 0755 /srv/offline/minio /usr/local/bin/minio
install -m 0755 /srv/offline/mc /usr/local/bin/mc
```

```text
minio --version
minio version RELEASE.2025-09-07T16-13-09Z (commit-id=07c3a429bfed433e49018cb0f78a52145d4bedeb)
Runtime: go1.24.6 linux/amd64
License: GNU AGPLv3 - https://www.gnu.org/licenses/agpl-3.0.html
Copyright: 2015-2025 MinIO, Inc.
```

```text
mc --version
mc version RELEASE.2025-08-13T08-35-41Z (commit-id=7394ce0dd2a80935aded936b09fa12cbb3cb8096)
Runtime: go1.24.6 linux/amd64
Copyright (c) 2015-2025 MinIO, Inc.
License GNU AGPLv3 <https://www.gnu.org/licenses/agpl-3.0.html>
```

```bash
# MinIO 서비스를 실행할 OS 계정 minio를 확인하고, 없으면 대화형 로그인이 차단된 시스템 계정으로 만든다.
getent passwd minio || useradd --system --user-group --home-dir /var/lib/minio --shell /sbin/nologin minio
install -d -m 0750 -o minio -g minio /var/lib/minio /data/minio
install -d -m 0750 -o root -g minio /etc/minio /etc/minio/certs
df -h /data/minio
```

<a id="minio-admin"></a>

#### MinIO 관리자 계정 생성, 조회

##### 기존 관리자 ID 조회

`ai-platform`의 비공개 root 터미널에서 실행한다.

```text
more /etc/minio/minio.env
MINIO_ROOT_USER=nativepocadmin
MINIO_ROOT_PASSWORD=****
MINIO_DOMAIN=s3.amazonaws.com,s3.us-east-1.amazonaws.com
MINIO_SITE_REGION=us-east-1
```

`MINIO_ROOT_USER`는 MinIO 관리자 ID이고 `MINIO_ROOT_PASSWORD`는 관리자 비밀번호다. 터미널에는 실제 값이 표시된다. 이 문서에서는 비밀번호가 노출되지 않도록 `****`로 가렸다. 두 항목에 값이 있으면 기존 자격 증명을 사용한다.

신규 서버에서 파일이 없으면 아래 [관리자 계정 생성](#minio-admin-create)으로 이동한다. 이미 MinIO가 설치된 서버에서 파일이나 항목을 찾을 수 없으면 [서비스 실행 상태 확인](#minio-status)의 `EnvironmentFiles`에 표시된 경로를 확인한다.

<a id="minio-admin-create"></a>

##### 관리자 계정 생성

비공개 터미널에서 아래 명령으로 관리자 secret을 생성하고, 정한 관리자 ID와 함께 비밀 저장소에 보관한다. 이 예제의 ID는 영문·숫자 3자 이상이며, secret은 아래 명령이 출력하는 64자리 16진수다.

```bash
openssl rand -hex 32
```

> **키 위치**　최초 설치 시 바로 위에서 생성해 보관한 값을 입력한다. 이 블록이 `ai-platform`의 `/etc/minio/minio.env`에 관리자 ID를 `MINIO_ROOT_USER`, secret을 `MINIO_ROOT_PASSWORD`로 저장한다.

다음 블록 전체를 실행한 뒤 프롬프트에 ID와 secret을 차례로 입력한다. 설정 파일은 root만 읽고 쓸 수 있으며, 다음 절에서 등록할 `minio-native.service`가 첫 기동 때 읽는다.

```bash
(
    if [[ -e /etc/minio/minio.env || -L /etc/minio/minio.env ]] ||
       [[ $(systemctl show minio-native.service -p LoadState --value) != not-found ]] ||
       [[ -d /data/minio/.minio.sys ]] || pgrep -x minio >/dev/null; then
        echo '기존 MinIO 설정·유닛·데이터·프로세스를 먼저 확인하세요.'
        exit 1
    fi

    read -rp '신규 MinIO 관리자 ID: ' admin_id
    read -rsp '보관한 관리자 secret: ' admin_secret
    echo
    if [[ ! $admin_id =~ ^[a-zA-Z0-9]{3,}$ || ! $admin_secret =~ ^[a-fA-F0-9]{64}$ ]]; then
        echo 'ID와 secret의 입력 형식을 확인하세요.'
        exit 1
    fi

    umask 077
    set -o noclobber
    # MinIO가 첫 기동 때 읽을 관리자 ID와 secret을 설정 파일에 저장한다.
    printf 'MINIO_ROOT_USER=%s\nMINIO_ROOT_PASSWORD=%s\n' "$admin_id" "$admin_secret" > /etc/minio/minio.env
)
```

저장된 관리자 ID와 파일 권한을 확인한다. 두 번째 명령의 기대값은 `600 root`다.

```bash
grep '^MINIO_ROOT_USER=' /etc/minio/minio.env
stat -c '%a %U' /etc/minio/minio.env
```

신규 구축에서는 reader와 writer에도 서로 다른 ID를 정하고, `openssl rand -hex 32`를 각각 한 번씩 실행해 두 secret을 보관한다. Writer 키는 [2-1의 Polaris 서비스 설정](#polaris)에도 사용한다.

<a id="minio-unit"></a>

#### MinIO systemd 유닛 등록

유닛 파일은 Linux의 서비스 관리자 `systemd`가 MinIO를 어떤 계정으로, 어떤 명령과 설정으로 실행할지 적어 둔 파일이다. 여기서 **등록**은 `minio-native.service` 파일을 만들고 `systemctl daemon-reload`로 systemd가 그 내용을 읽게 하는 작업이다. TLS와 사설 DNS를 준비한 뒤 [4-3](#transport)에서 `systemctl enable --now minio-native`를 실행하면 MinIO가 즉시 시작되고 다음 부팅 때도 자동으로 시작된다.

##### 1. 유닛 파일 작성

신규 VM에서 관리자 설정을 마친 뒤 root 셸에서 아래 파일을 작성한다. `EnvironmentFile`은 앞에서 작성한 `/etc/minio/minio.env`를 가리킨다.

`MINIO_DOMAIN`에는 Oracle이 버킷 이름을 붙여 요청하는 두 S3 도메인을 지정한다.

```bash
(
    set -e
    set -o noclobber
    if [[ $(systemctl show minio-native.service -p LoadState --value) != not-found ]] || pgrep -x minio >/dev/null; then
        echo '기존 MinIO 유닛 또는 프로세스가 있습니다. 관리자 조회로 이동하세요.'
        exit 1
    fi
    cat > /etc/systemd/system/minio-native.service <<'UNIT'
[Unit]
Description=Native Iceberg lab minio
After=network-online.target
Wants=network-online.target
[Service]
User=minio
Group=minio
WorkingDirectory=/var/lib/minio
EnvironmentFile=/etc/minio/minio.env
Environment=MINIO_DOMAIN=s3.amazonaws.com,s3.us-east-1.amazonaws.com
Environment=MINIO_SITE_REGION=us-east-1
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/minio server --address 10.0.163.202:443 --console-address 127.0.0.1:9001 --certs-dir /etc/minio/certs /data/minio
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
)
```

##### 2. systemd에 유닛 등록 및 상태 확인

```text
# 새로 작성한 minio-native.service 유닛을 systemd에 등록한다.
systemctl daemon-reload &&
    systemctl show minio-native.service -p LoadState -p ActiveState -p EnvironmentFiles
EnvironmentFiles=/etc/minio/minio.env (ignore_errors=no)
LoadState=loaded
ActiveState=active
```

신규 등록 직후의 기대값은 `LoadState=loaded`, `ActiveState=inactive`이며, `EnvironmentFiles`에 `/etc/minio/minio.env`가 표시된다. TLS와 사설 DNS를 구성한 뒤 [4-3](#transport)에서 처음 기동한다.

<a id="s3-region"></a>

#### 고객 환경의 S3 리전명

MinIO의 `MINIO_SITE_REGION`에는 `seoul-dc1` 같은 고객 정의 리전명을 지정할 수 있다. 이 Oracle 26ai–Polaris–MinIO 구성에서 SQL 조회까지 검증한 값은 **`us-east-1`**이다. [MinIO 리전 설정](https://github.com/minio/minio/blob/master/docs/config/README.md)

<a id="polaris"></a>

## 2. Apache Polaris 구성

**구성 서버**　Polaris VM `aiagent` · Oracle Linux 8.10 · 공인 IP `***.***.***.***` · 내부 IP `10.0.123.24`.

### 2-1. JDK 21·Polaris 1.6.0 설치와 서비스 준비

`aiagent`에서 `sudo -i`로 root 셸을 연다. 기존 VM은 `systemctl cat polaris-native`와 `/opt/polaris-java21/bin/java -version`으로 기존 설치를 확인한다. 이미 설치된 VM은 다음 [TLS 인증서 확인](#tls)부터 진행한다. 신규 서버에서는 OL8용 의존 RPM, Linux용 JDK 21과 Polaris 바이너리 배포본을 내부 반입한다. 아래 tar 명령은 각 압축 파일에 최상위 디렉터리가 하나인 배포본 기준이다. [Apache Polaris 1.6.0 배포본](https://polaris.apache.org/downloads/1.6.0/)

```bash
dnf --disablerepo='*' install /srv/offline/rpms/polaris/*.rpm
tar -tf /srv/offline/jdk21.tar.gz | head
tar -tf /srv/offline/polaris-bin.tgz | head
install -d /opt/polaris-java21 /opt/polaris
tar -xf /srv/offline/jdk21.tar.gz --strip-components=1 -C /opt/polaris-java21
tar -xf /srv/offline/polaris-bin.tgz --strip-components=1 -C /opt/polaris
/opt/polaris-java21/bin/java -version
test -x /opt/polaris/bin/server
getent passwd polaris || useradd --system --user-group --home-dir /var/lib/polaris --shell /sbin/nologin polaris
install -d -o polaris -g polaris -m 0750 /var/lib/polaris /opt/polaris/server/logs
install -d -o root -g polaris -m 0750 /etc/polaris /etc/polaris/certs
```

최초 부팅에 쓸 관리자 client ID는 이 예제에서 `root`로 정한다. `openssl rand -hex 32`로 새 관리자 secret을 발급해 비밀 관리 도구에 보관하고 아래 첫 질문에 입력한다. 나머지 두 값은 [1-1](#minio)에서 정한 MinIO writer의 ID와 secret이다. 기존 VM은 구축 당시의 관리용 client ID를 사용한다.

> **키 위치**　신규 관리자 secret은 위에서 생성한 값을 입력한다. 이 블록이 `aiagent`의 `/etc/polaris/polaris.env`에 `POLARIS_BOOTSTRAP_CREDENTIALS`의 세 번째 항목으로 저장한다. 검증 VM에서 기존 관리자 키를 확인할 때는 `/etc/polaris/bootstrap/polaris-auth.env`의 `POLARIS_ROOT_CLIENT_SECRET`을 본다.
>
> MinIO Writer는 `ai-platform`의 `/home/opc/native-iceberg-poc/config/polaris-s3.env`에서 `POLARIS_S3_ACCESS_KEY`와 `POLARIS_S3_SECRET_KEY`를 확인한다. 신규 구축 시에는 1-1에서 정한 Writer 키를 입력한다.

```bash
if [[ ! -e /etc/polaris/polaris.env ]]; then
    read -rsp '신규 Polaris 관리자 secret: ' oauth_secret; echo
    read -rp 'MinIO writer ID: ' writer_id
    read -rsp 'MinIO writer secret: ' writer_secret; echo
    (umask 077; printf 'POLARIS_BOOTSTRAP_CREDENTIALS=POLARIS,root,%s\nAWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$oauth_secret" "$writer_id" "$writer_secret" > /etc/polaris/polaris.env)
    unset oauth_secret writer_id writer_secret
fi
printf 'nameserver 10.0.123.24\noptions use-vc timeout:2 attempts:1\n' > /etc/polaris/private-resolv.conf
chmod 0644 /etc/polaris/private-resolv.conf
```

신규 서비스의 리스너는 `10.0.123.24:443`, 관리 포트는 `127.0.0.1:8182`다. 유닛을 등록하고 [3절](#tls)로 이동한다. 운영 VM의 기존 유닛은 해당 서버의 신뢰 저장소와 부팅 복구 설정을 포함한다.

```bash
cat > /etc/systemd/system/polaris-native.service <<'UNIT'
[Unit]
Description=Native Iceberg lab polaris
After=network-online.target iceberg-dns.service
Wants=network-online.target iceberg-dns.service
[Service]
User=polaris
Group=polaris
WorkingDirectory=/var/lib/polaris
EnvironmentFile=/etc/polaris/polaris.env
BindReadOnlyPaths=/etc/polaris/private-resolv.conf:/etc/resolv.conf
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
Environment=QUARKUS_OTEL_SDK_DISABLED=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/opt/polaris/bin/server
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl cat polaris-native.service
```

이 실습은 `in-memory` 메타스토어를 사용한다. Polaris 재시작 시 MinIO에는 파일이 남고 Polaris의 테이블 등록·principal·역할은 다시 준비해야 한다. 검증 VM의 고정 테이블 자동 복구와 신규 reader 재발급은 [서비스 운영](#operations)에서 확인한다. [Polaris JDBC 메타스토어](https://polaris.apache.org/guides/jdbc/)

<a id="tls"></a>

## 3. MinIO와 Polaris의 TLS 인증서 구성

**구성 서버**　`ai-platform`에서 MinIO 키와 CSR을, `aiagent`에서 Polaris 키와 CSR을 만든다. 내부 CA 담당자에게 CSR만 전달한다. 인증서가 이미 설치된 VM은 새 키 생성 단계를 건너뛰고 인증서 검증부터 진행한다.

### 3-1. MinIO와 Polaris의 인증서 서명 요청(CSR) 생성

#### MinIO CSR

`ai-platform` root 셸에서 실행한다. 서명 시 내부 CA의 TLS 서버 프로필에 아래 SAN을 전부 포함한다. MinIO는 내부 서비스명과 Oracle이 사용하는 글로벌·리전 버킷 이름을 한 인증서로 검증한다.

```bash
cd /etc/minio/certs
if [[ ! -e private.key && ! -e server.csr && ! -e public.crt ]]; then
    (umask 077; openssl req -new -newkey rsa:3072 -nodes -sha256 \
        -subj '/CN=ai-platform.subnet0lab23ai.labswoko.oraclevcn.com' \
        -addext 'subjectAltName=DNS:ai-platform.subnet0lab23ai.labswoko.oraclevcn.com,DNS:ai-platform,DNS:iceberg-native-poc.s3.amazonaws.com,DNS:iceberg-native-poc.s3.us-east-1.amazonaws.com,IP:10.0.163.202' \
        -keyout private.key -out server.csr)
fi
test ! -f server.csr || openssl req -in server.csr -noout -verify -text | grep -A1 'Subject Alternative Name'
```

#### Polaris CSR

`aiagent` root 셸에서 실행한다. Oracle이 Polaris에 접속할 때 사용하는 서비스 이름을 SAN에 넣는다.

```bash
cd /etc/polaris/certs
if [[ ! -e native443.key && ! -e server.csr && ! -e native443.crt ]]; then
    (umask 077; openssl req -new -newkey rsa:3072 -nodes -sha256 \
        -subj '/CN=polaris-443.native-iceberg.test' \
        -addext 'subjectAltName=DNS:polaris-443.native-iceberg.test,IP:10.0.123.24' \
        -keyout native443.key -out server.csr)
fi
test ! -f server.csr || openssl req -in server.csr -noout -verify -text | grep -A1 'Subject Alternative Name'
```

<a id="ca-sign"></a>

### 3-2. 내부 CA에서 두 CSR 서명

내부 CA가 OpenSSL CA를 운영할 때 쓰는 명령이다. CA 관리자는 각 VM의 `server.csr`를 각각 `minio.csr`, `polaris.csr`로 받아 작업 디렉터리에 둔다. 아래 `/etc/pki/CA/openssl.cnf`는 이미 초기화된 조직 CA의 설정 파일 경로 예시다. 요청된 SAN을 확인하고 발급할 이름을 프로필에 직접 기입한다. `aiagent`나 `ai-platform`에는 발급한 공개 인증서와 공개 CA 체인을 전달한다.

```bash
cat > iceberg-server.ext <<'EXT'
[minio_tls]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:ai-platform.subnet0lab23ai.labswoko.oraclevcn.com,DNS:ai-platform,DNS:iceberg-native-poc.s3.amazonaws.com,DNS:iceberg-native-poc.s3.us-east-1.amazonaws.com,IP:10.0.163.202
[polaris_tls]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:polaris-443.native-iceberg.test,IP:10.0.123.24
EXT
openssl req -in minio.csr -noout -verify -subject
openssl req -in polaris.csr -noout -verify -subject
```

```bash
openssl ca -config /etc/pki/CA/openssl.cnf -extfile iceberg-server.ext -extensions minio_tls \
    -md sha256 -days 365 -notext -in minio.csr -out minio-server.crt
```

```bash
openssl ca -config /etc/pki/CA/openssl.cnf -extfile iceberg-server.ext -extensions polaris_tls \
    -md sha256 -days 365 -notext -in polaris.csr -out polaris-server.crt
```

### 3-3. 서명된 서버 인증서 설치와 검증

#### MinIO 인증서 설치 · ai-platform

내부 CA가 서명한 서버 인증서를 `/srv/offline/certs/minio-server.crt`, 발급 CA의 공개 신뢰 체인을 `/srv/offline/certs/lab-ca.pem`으로 반입한다. 아래 설치 명령은 최초 배포용이다. 중간 CA를 사용하는 곳은 리스너에 서버 인증서와 중간 인증서를 순서대로 담은 체인을 배포한다.

```bash
install -D -m 0644 /srv/offline/certs/lab-ca.pem /home/opc/native-iceberg-poc/certs/native-poc-ca.crt
install -m 0644 /srv/offline/certs/minio-server.crt /etc/minio/certs/public.crt
chown root:minio /etc/minio/certs/private.key
chmod 0640 /etc/minio/certs/private.key
```

```bash
cd /etc/minio/certs
openssl x509 -in public.crt -noout -subject -issuer -ext subjectAltName
diff <(openssl x509 -in public.crt -pubkey -noout) <(openssl pkey -in private.key -pubout)
openssl verify -purpose sslserver -CAfile /home/opc/native-iceberg-poc/certs/native-poc-ca.crt -verify_hostname ai-platform.subnet0lab23ai.labswoko.oraclevcn.com public.crt
```

#### Polaris 인증서 설치 · aiagent

내부 CA가 서명한 서버 인증서를 `/srv/offline/certs/polaris-server.crt`, 발급 CA의 공개 신뢰 체인을 `/srv/offline/certs/lab-ca.pem`으로 반입한다. 아래 설치 명령은 최초 배포용이다. 중간 CA를 사용하는 곳은 리스너에 서버 인증서와 중간 인증서를 순서대로 담은 체인을 배포한다.

```bash
install -D -m 0644 /srv/offline/certs/lab-ca.pem /etc/polaris/certs/ca.crt
install -m 0644 /srv/offline/certs/polaris-server.crt /etc/polaris/certs/native443.crt
chown root:polaris /etc/polaris/certs/native443.key
chmod 0640 /etc/polaris/certs/native443.key
```

```bash
cd /etc/polaris/certs
openssl x509 -in native443.crt -noout -subject -issuer -ext subjectAltName
diff <(openssl x509 -in native443.crt -pubkey -noout) <(openssl pkey -in native443.key -pubout)
openssl verify -purpose sslserver -CAfile /etc/polaris/certs/ca.crt -verify_hostname polaris-443.native-iceberg.test native443.crt
```

### 3-4. Polaris JVM과 DB 클라이언트의 CA 신뢰

`aiagent` root 셸에서 다음을 실행한다. 기본 JDK 신뢰 저장소를 사용하는 신규 서비스는 아래 `keytool`로 등록한다. 기존 VM은 서비스에 지정된 `/etc/polaris/certs/truststore.p12`에서 CA를 확인한다.

```bash
install -m 0644 /etc/polaris/certs/ca.crt /etc/pki/ca-trust/source/anchors/native-iceberg-ca.crt
update-ca-trust
/opt/polaris-java21/bin/keytool -list -cacerts -alias native-iceberg-ca
```

기존 VM의 서비스 전용 저장소는 아래 명령으로 목록과 SHA-256 지문을 확인한다.

```bash
/opt/polaris-java21/bin/keytool -list -v -storetype PKCS12 -keystore /etc/polaris/certs/truststore.p12
```

기본 저장소를 쓰는 신규 서비스에서 해당 CA가 없을 때만 등록한다. 지문을 내부 CA의 배포 기록과 대조한다.

```bash
/opt/polaris-java21/bin/keytool -importcert -cacerts -alias native-iceberg-ca -file /etc/polaris/certs/ca.crt
```

`db-26-2` root 셸에서 같은 CA 공개 파일과 오프라인 도구를 준비한다. DB 프로세스가 사용할 Wallet 등록은 [Oracle Wallet 구성](#code-wallet)에서 진행한다.

```bash
dnf --disablerepo='*' install /srv/offline/rpms/db/*.rpm
install -d -m 0750 -o oracle -g oinstall /home/oracle/native-iceberg-poc/certs
install -m 0644 -o oracle -g oinstall /srv/offline/certs/lab-ca.pem /home/oracle/native-iceberg-poc/certs/native-poc-ca.crt
openssl x509 -in /home/oracle/native-iceberg-poc/certs/native-poc-ca.crt -noout -subject -fingerprint -sha256
```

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

프로젝트 전용 nftables 테이블에서 세 VM만 허용한다. `nft list tables`로 같은 이름의 기존 테이블이 다른 서비스에 속하지 않는지 확인하고 신규 구성에서 적용한다. OS 방화벽과 VM 네트워크 규칙에도 [통신 표](#topology)의 출발지·포트가 열려 있어야 한다.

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

`resolv.conf`에서 유일한 nameserver가 `10.0.123.24`이고 options에 `use-vc`가 있는지 확인한다. `aiagent`에서는 [2-1](#polaris)에서 만든 `/etc/polaris/private-resolv.conf`가 systemd의 `BindReadOnlyPaths`를 통해 JVM에 적용된다.

<a id="transport"></a>

### 4-3. HTTPS 기동 및 DB에서 실제 연결 검증

`ai-platform` root 셸에서 1-1의 관리자 설정과 3-3에서 설치한 인증서와 해당 키가 준비되었는지 확인하고 MinIO를 처음 기동한다.

```bash
test -s /etc/minio/certs/public.crt && test -s /etc/minio/certs/private.key && systemctl enable --now minio-native
systemctl is-active minio-native
```

<a id="minio-ready"></a>

기동 중인 MinIO의 HTTPS 준비 상태만 확인할 때는 `ai-platform`의 root 셸에서 아래 조회를 실행한다.

```bash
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

HTTPS 확인이 끝나면 오브젝트 스토리지 VM으로 돌아와 MinIO 계정과 버킷을 준비한다.

<a id="inventory-data"></a>

## 5. 데이터 준비

**실행 서버**　오브젝트 스토리지 VM `ai-platform`. CSV 3개와 Parquet 2개에 각각 주문 30건을 담는다. 전체 150건의 주문 ID는 파일 간에 중복되지 않는다. 각 파일에는 `order_id`, `product`, `quantity` 열이 있다. [원천 파일 5개](samples/file-inventory/)

<a id="storage-keys"></a>

### 5-1. MinIO 읽기·쓰기 ID와 키 등록 및 조회

#### 공통 준비

[4-3](#transport)의 HTTPS 확인 후 `ai-platform`의 root 셸에서 진행한다. 먼저 `mc`가 내부 CA를 신뢰하도록 설정하고 관리자 별칭을 등록한다. `mc alias set`이 묻는 access key와 secret key에 앞에서 [조회하거나 새로 설정한 관리자 ID](#minio-admin)와 비밀 저장소에 보관한 관리자 secret을 입력한다. [MinIO 사용자 생성 CLI](https://github.com/minio/mc/blob/master/cmd/admin-user-add.go)

> **키 위치**　`ai-platform`의 `/etc/minio/minio.env`에서 ID는 `MINIO_ROOT_USER`, secret은 `MINIO_ROOT_PASSWORD`를 사용한다.

```bash
export MC_CONFIG_DIR=/root/.mc-iceberg-lab
install -d -m 0700 "$MC_CONFIG_DIR/certs/CAs"
install -m 0644 /home/opc/native-iceberg-poc/certs/native-poc-ca.crt "$MC_CONFIG_DIR/certs/CAs/lab.pem"
# mc에 MinIO 관리자 접속 별칭 native-poc을 등록한다.
mc alias set native-poc https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com --api S3v4 --path on
```

```text
mc admin info native-poc
●  ai-platform.subnet0lab23ai.labswoko.oraclevcn.com
   Uptime: 3 hours
   Version: 2025-09-07T16:13:09Z
   Network: 1/1 OK
   Drives: 1/1 OK
   Pool: 1

┌──────┬───────────────────────┬─────────────────────┬──────────────┐
│ Pool │ Drives Usage          │ Erasure stripe size │ Erasure sets │
│ 1st  │ 45.0% (total: 29 GiB) │ 1                   │ 1            │
└──────┴───────────────────────┴─────────────────────┴──────────────┘

10 KiB Used, 1 Bucket, 6 Objects
1 drive online, 0 drives offline, EC:0
```

```text
mc admin user ls native-poc
enabled    nativepocreader       native-iceberg-re...
enabled    nativepolaris         native-polaris-st...
```

```bash
install -d -m 0700 /root/.mc-iceberg-lab/policies
```

#### 정책 JSON 속성

`reader.json`과 `writer.json`은 계정에 연결할 MinIO 접근 정책이다. 각 규칙은 `Action`에 적은 작업을 `Resource`에 적은 대상에 적용한다. [MinIO 정책과 S3 작업](https://docs.min.io/aistor/administration/iam/access/) · [IAM 정책 JSON 속성](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_elements.html)

| 속성 | 이 예제에서의 의미 |
| --- | --- |
| `Version` | `2012-10-17`은 MinIO가 해석할 IAM 정책 문법의 버전이다. |
| `Statement` | 권한 규칙의 배열이다. 첫 번째 규칙은 버킷에, 두 번째 규칙은 `iceberg/`로 시작하는 객체에 적용한다. |
| `Effect` | `Allow`는 해당 규칙의 작업을 허용한다. |
| `Action` | 허용할 S3 API 작업이다. 두 계정 모두 `s3:GetBucketLocation`으로 버킷 리전을 확인하고 `s3:ListBucket`으로 버킷 안의 객체 이름을 조회한다. |
| `Resource` | 작업 대상을 식별하는 문자열(ARN)이다. `arn:aws:s3:::iceberg-native-poc`은 버킷 자체를, `arn:aws:s3:::iceberg-native-poc/iceberg/*`는 그 버킷에서 키가 `iceberg/`로 시작하는 객체를 지정한다. |

두 정책 모두 버킷 전체의 객체 이름을 나열할 수 있다. 객체 내용을 읽거나 쓰는 권한은 두 번째 규칙의 `iceberg/*` 범위에 적용된다.

<a id="minio-reader"></a>

#### Reader 생성

Reader ID와 secret은 Oracle의 [`NATIVE_MINIO_CRED`](#code-credentials)에 등록한다. `iceberg-reader` 정책은 `s3:GetObject`로 `iceberg/` 아래의 Iceberg 메타데이터와 Parquet 파일을 읽을 수 있게 한다. 최초 설치에서 다음 정책을 등록한다.

```bash
cd /root/.mc-iceberg-lab/policies
cat > reader.json <<'POLICY'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetBucketLocation", "s3:ListBucket"],
      "Resource": ["arn:aws:s3:::iceberg-native-poc"]
    },
    {
      "Effect": "Allow",
      "Action": ["s3:GetObject"],
      "Resource": ["arn:aws:s3:::iceberg-native-poc/iceberg/*"]
    }
  ]
}
POLICY
# reader.json에 정의한 권한을 MinIO에 iceberg-reader 정책으로 등록한다.
mc admin policy create native-poc iceberg-reader reader.json
```

`mc admin user ls native-poc` 결과에 사용할 Reader ID가 있으면 해당 ID로 정책 연결 단계부터 진행한다. 없으면 아래 명령을 실행하고 1-1에서 보관한 Reader ID와 secret을 입력해 계정을 생성한다.

> **검증 VM의 키 위치**　`ai-platform`의 `/home/opc/native-iceberg-poc/config/s3-test.env`에서 ID는 `TEST_ACCESS_KEY`, secret은 `TEST_SECRET_KEY`를 사용한다.

```bash
# 프롬프트에 Reader ID와 secret을 입력해 MinIO 계정을 생성한다.
mc admin user add native-poc
```

`iceberg-reader` 정책을 연결할 Reader ID를 입력한다.

```bash
read -rp 'MinIO reader ID: ' reader_id
```

```bash
# iceberg-reader 정책을 Reader 계정에 연결해 iceberg/ 아래 객체의 읽기 권한을 부여한다.
mc admin policy attach native-poc iceberg-reader --user "$reader_id"
mc admin user info native-poc "$reader_id"
mc admin policy info native-poc iceberg-reader
```

`mc admin user info`에서 Reader의 ID·상태와 연결된 `iceberg-reader` 정책을 확인한다. `mc admin policy info`에서 위 JSON과 같은 권한이 등록됐는지 확인한다. 접속할 때는 발급 시 보관한 secret을 사용한다.

<a id="minio-writer"></a>

#### Writer 생성

Writer ID와 secret은 Polaris 서비스와 [PyIceberg 적재기](#inventory-commit)에 사용한다. `iceberg-writer` 정책은 `iceberg/` 아래에서 `s3:GetObject`로 객체를 읽고, `s3:PutObject`로 쓰고, `s3:DeleteObject`로 삭제할 수 있게 한다. `s3:ListMultipartUploadParts`는 진행 중인 멀티파트 업로드의 파트 목록을 조회하고, `s3:AbortMultipartUpload`는 해당 업로드를 취소한다. 최초 설치에서 다음 정책을 등록한다.

```bash
cd /root/.mc-iceberg-lab/policies
cat > writer.json <<'POLICY'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetBucketLocation", "s3:ListBucket"],
      "Resource": ["arn:aws:s3:::iceberg-native-poc"]
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": ["arn:aws:s3:::iceberg-native-poc/iceberg/*"]
    }
  ]
}
POLICY
# writer.json에 정의한 권한을 MinIO에 iceberg-writer 정책으로 등록한다.
mc admin policy create native-poc iceberg-writer writer.json
```

`mc admin user ls native-poc` 결과에 사용할 Writer ID가 있으면 해당 ID로 정책 연결 단계부터 진행한다. 없으면 아래 명령을 실행하고 1-1에서 보관한 Writer ID와 secret을 입력해 계정을 생성한다.

> **검증 VM의 키 위치**　`ai-platform`의 `/home/opc/native-iceberg-poc/config/polaris-s3.env`에서 ID는 `POLARIS_S3_ACCESS_KEY`, secret은 `POLARIS_S3_SECRET_KEY`를 사용한다.

```bash
# 프롬프트에 Writer ID와 secret을 입력해 MinIO 계정을 생성한다.
mc admin user add native-poc
```

`iceberg-writer` 정책을 연결할 Writer ID를 입력한다.

```bash
read -rp 'MinIO writer ID: ' writer_id
```

```bash
# iceberg-writer 정책을 Writer 계정에 연결해 iceberg/ 아래 객체의 읽기·쓰기·삭제 권한을 부여한다.
mc admin policy attach native-poc iceberg-writer --user "$writer_id"
mc admin user info native-poc "$writer_id"
mc admin policy info native-poc iceberg-writer
```

`mc admin user info`에서 Writer의 ID·상태와 연결된 `iceberg-writer` 정책을 확인한다. `mc admin policy info`에서 위 JSON과 같은 권한이 등록됐는지 확인한다. 접속할 때는 발급 시 보관한 secret을 사용한다.

<a id="bucket"></a>

### 5-2. 버킷 생성·조회

같은 `ai-platform` 관리자 셸에서 실습 버킷을 만들고 목록을 확인한다.

```bash
# us-east-1에 iceberg-native-poc 버킷을 생성한다. 이미 있으면 기존 버킷을 사용한다.
mc mb --ignore-existing --region us-east-1 native-poc/iceberg-native-poc
mc ls native-poc
mc stat native-poc/iceberg-native-poc
```

<a id="source-files"></a>

### 5-3. 원천 파일 생성

`ai-platform`에서 적재 프로세스가 쓸 사설 DNS를 준비한다. 새 셸에서 시작한 프로세스는 Polaris와 MinIO 이름을 `10.0.123.24`의 DNS에 질의한다.

```bash
sudo -i
install -d -m 0755 /etc/minio
cat > /etc/minio/file-inventory-resolv.conf <<'DNS'
nameserver 10.0.123.24
options use-vc timeout:2 attempts:1
DNS
unshare --mount --propagation private bash
mount --bind /etc/minio/file-inventory-resolv.conf /etc/resolv.conf
sudo -iu opc
```

```bash
getent ahostsv4 polaris-443.native-iceberg.test
getent ahostsv4 ai-platform.subnet0lab23ai.labswoko.oraclevcn.com
mkdir -p /home/opc/native-iceberg-poc/file-inventory
cd /home/opc/native-iceberg-poc/file-inventory
```

주소는 순서대로 `10.0.123.24`, `10.0.163.202`다. 신규 환경은 Python 3.12와 호환 wheel을 반입해 가상환경을 준비한다. 검증 서버에는 아래 가상환경이 있다.

```bash
python3.12 -m venv /home/opc/native-iceberg-poc/venv
source /home/opc/native-iceberg-poc/venv/bin/activate
python -m pip install --no-index --find-links=/srv/offline/wheels 'pyiceberg[pyarrow]==0.12.0' 'pyarrow==26.0.1' 'boto3==1.44.21' requests
```

기존 가상환경에서는 같은 작업 디렉터리에서 다음을 실행한다. CA 파일은 [내부 CA로 서명](#ca-sign)할 때 사용한 공개 인증서다.

```bash
source /home/opc/native-iceberg-poc/venv/bin/activate
export ICEBERG_CA_FILE=/home/opc/native-iceberg-poc/certs/native-poc-ca.crt
export REQUESTS_CA_BUNDLE="$ICEBERG_CA_FILE" AWS_CA_BUNDLE="$ICEBERG_CA_FILE" SSL_CERT_FILE="$ICEBERG_CA_FILE"
export AWS_EC2_METADATA_DISABLED=true NO_PROXY='*' no_proxy='*'
```

```bash
python - <<'PY'
"""Create three CSV and two Parquet files with 30 orders each."""
import csv
import io
from pathlib import Path

import pyarrow as pa
import pyarrow.parquet as pq

source = Path("source/30-orders")
source.mkdir(parents=True, exist_ok=True)
columns = ["order_id", "product", "quantity"]
samples = {
    "orders_01.csv": [(1001, "NOTEBOOK", 2), (1002, "PEN", 5), (1003, "FOLDER", 3)],
    "orders_02.csv": [(1004, "PENCIL", 4), (1005, "RULER", 1)],
    "orders_03.csv": [(1006, "ERASER", 6), (1007, "CLIP", 8)],
    "orders_04.parquet": [(1008, "TAPE", 2), (1009, "PAPER", 7)],
    "orders_05.parquet": [(1010, "CARD", 3), (1011, "LABEL", 9)],
}
products = ["NOTEBOOK", "PEN", "FOLDER", "PENCIL", "RULER", "ERASER", "CLIP",
            "TAPE", "PAPER", "CARD", "LABEL", "MARKER", "BINDER"]
next_order_id = 1012
for name, rows in samples.items():
    # 기존 주문을 유지하고, 새 주문 ID가 파일 전체에서 한 번만 나오도록 채운다.
    while len(rows) < 30:
        index = next_order_id - 1012
        rows.append((next_order_id, products[index % len(products)], 1 + index % 9))
        next_order_id += 1
    if name.endswith(".csv"):
        out = io.StringIO()
        csv.writer(out, lineterminator="\n").writerows([columns, *rows])
        body = out.getvalue().encode("utf-8")
    else:
        buf = io.BytesIO()
        pq.write_table(pa.table(dict(zip(columns, zip(*rows)))), buf, compression="snappy")
        body = buf.getvalue()
    path = source / name
    if path.exists():
        if path.read_bytes() != body:
            raise SystemExit(f"Existing source differs: {path}")
    else:
        with path.open("xb") as handle:
            handle.write(body)
    print(name, len(rows), "orders", len(body), "bytes")
PY
```
```text
orders_01.csv 30 orders 427 bytes
orders_02.csv 30 orders 422 bytes
orders_03.csv 30 orders 423 bytes
orders_04.parquet 30 orders 1369 bytes
orders_05.parquet 30 orders 1369 bytes
```

<a id="source-upload"></a>

### 5-4. 원천 파일을 MinIO에 업로드

같은 셸에 [5-1에서 생성한 MinIO Writer 키](#minio-writer)를 입력한다. 아래 `put_object`는 원천 파일을 그대로 저장하고, `head_object`는 저장한 파일의 크기와 SHA-256 속성을 확인한다.

> **검증 VM의 키 위치**　`ai-platform`의 `/home/opc/native-iceberg-poc/config/polaris-s3.env`에서 ID는 `POLARIS_S3_ACCESS_KEY`, secret은 `POLARIS_S3_SECRET_KEY`를 사용한다.

```bash
read -rp 'MinIO writer access key ID: ' AWS_ACCESS_KEY_ID
read -rsp 'MinIO writer secret key: ' AWS_SECRET_ACCESS_KEY; echo
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
```

```bash
python - <<'PY'
"""Upload the five source files and check their MinIO object metadata."""
import hashlib
import os
from pathlib import Path

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

s3 = boto3.client(
    "s3", endpoint_url="https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com",
    region_name="us-east-1", verify=os.environ["ICEBERG_CA_FILE"],
    config=Config(signature_version="s3v4", s3={"addressing_style": "path"}, proxies={}),
)
bucket = "iceberg-native-poc"
for name in ("orders_01.csv", "orders_02.csv", "orders_03.csv",
             "orders_04.parquet", "orders_05.parquet"):
    source = Path("source/30-orders") / name
    key = "iceberg/incoming/file-inventory/30-orders/" + name
    body = source.read_bytes()
    digest = hashlib.sha256(body).hexdigest()
    # 기존 객체는 HEAD로 확인한다. 새 키만 조건부 업로드한다.
    try:
        head = s3.head_object(Bucket=bucket, Key=key)
    except ClientError as error:
        if error.response["ResponseMetadata"]["HTTPStatusCode"] != 404:
            raise
        try:
            s3.put_object(
                Bucket=bucket, Key=key, Body=body, IfNoneMatch="*",
                Metadata={"sha256": digest},
                ContentType="text/csv" if name.endswith(".csv") else "application/octet-stream",
            )
        except ClientError as conflict:
            if conflict.response["ResponseMetadata"]["HTTPStatusCode"] != 412:
                raise
        head = s3.head_object(Bucket=bucket, Key=key)
    if head["ContentLength"] != len(body) or head["Metadata"].get("sha256") != digest:
        raise ValueError(f"Different content at {key}")
    print(key, head["ContentLength"])
PY
```
```text
iceberg/incoming/file-inventory/30-orders/orders_01.csv 427
iceberg/incoming/file-inventory/30-orders/orders_02.csv 422
iceberg/incoming/file-inventory/30-orders/orders_03.csv 423
iceberg/incoming/file-inventory/30-orders/orders_04.parquet 1369
iceberg/incoming/file-inventory/30-orders/orders_05.parquet 1369
```

<a id="inventory-pipelines"></a>

## 6. 파이프라인 구성

<a id="inventory-commit"></a>

### 6-1. Iceberg 테이블 → Polaris 카탈로그 등록 파이프라인

**Iceberg 적재 엔진은 PyIceberg 0.12.0이며, 실행 서버는 `ai-platform`이다.** 아래 배치를 실행하면 MinIO의 원천 경로를 열거하고 객체 키에서 파일명·형식·조회 URI를 만들고 MinIO의 HEAD 응답에서 크기·업로드 시각·SHA-256 속성을 읽는다. **Iceberg의 한 행은 원천 파일 하나**다. 예를 들어 주문 30건이 든 `orders_01.csv`가 파일 목록에서 차지하는 행은 하나다.

| 순서 | 실행 주체와 호출 | 기록되는 내용 |
| --- | --- | --- |
| ① 테이블 준비 | PyIceberg의 `create_table` 또는 `load_table` | Polaris의 `native_catalog.NATIVE_POC.FILE_INVENTORY`와 MinIO의 테이블 위치 연결 |
| ② 데이터 쓰기 | PyIceberg의 `table.append(batch)` | 파일별 메타정보 5행을 담은 Parquet와 Iceberg 매니페스트·메타데이터를 MinIO의 `iceberg/NATIVE_POC/FILE_INVENTORY/`에 기록 |
| ③ 커밋 | PyIceberg가 Polaris REST API에 커밋 요청 | Polaris가 현재 메타데이터 위치를 갱신. 이후 Oracle이 새 스냅샷 조회 가능 |

적재 방식은 **수동 배치**다. 이전 샘플이 등록된 환경에서는 `table.overwrite`가 해당 파일의 목록 행만 새 객체 키로 교체한다. 이전 객체와 스냅샷은 보존된다. MinIO에 원천 파일을 올린 시점과 Polaris에서 새 파일 목록을 볼 수 있는 시점 사이에는 이 커밋 단계가 있다. 새 파일을 올린 뒤 이 단계를 다시 실행하면 새 객체 키에 해당하는 행을 추가한다. 카탈로그 쓰기에는 Polaris OAuth 자격 증명, MinIO 객체 쓰기에는 앞에서 입력한 S3 Writer 자격 증명을 사용한다. [PyIceberg 쓰기 API](https://py.iceberg.apache.org/api/)

> **키 위치**　검증 VM `ai-platform`의 `/home/opc/native-iceberg-poc/config/polaris-auth.env`에서 ID는 `POLARIS_ROOT_CLIENT_ID`, secret은 `POLARIS_ROOT_CLIENT_SECRET`를 사용한다. 신규 구축 시에는 [2-1](#polaris)에서 설정한 관리자 ID와 secret을 사용한다.

```bash
read -rp 'Polaris catalog writer client ID: ' POLARIS_CLIENT_ID
read -rsp 'Polaris catalog writer client secret: ' POLARIS_CLIENT_SECRET; echo
export POLARIS_CLIENT_ID POLARIS_CLIENT_SECRET
```

검증 VM에서는 카탈로그를 생성할 수 있는 구축용 principal을 사용했다. 같은 `ai-platform` 셸에서 실행한다.

```bash
python - <<'PY'
"""Commit MinIO source object metadata to the Iceberg REST catalog."""
import fcntl
import os
import re
from datetime import timezone
from urllib.parse import quote

import boto3
import pyarrow as pa
import requests
from botocore.config import Config
from botocore.exceptions import ClientError
from pyiceberg.catalog import load_catalog
from pyiceberg.expressions import In

bucket = "iceberg-native-poc"
source_root = "iceberg/incoming/file-inventory/"
prefix = source_root + "30-orders/"
endpoint = "https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com"
base = "https://polaris-443.native-iceberg.test"
ca = os.environ["ICEBERG_CA_FILE"]
location = "s3://iceberg-native-poc/iceberg/NATIVE_POC/FILE_INVENTORY"
pointer_key = "iceberg/file-inventory-control/committed-metadata.txt"
name = ("NATIVE_POC", "FILE_INVENTORY")
schema = pa.schema([("FILE_NAME", pa.string()), ("FILE_FORMAT", pa.string()),
                    ("OBJECT_KEY", pa.string()), ("SIZE_BYTES", pa.int64()),
                    ("UPLOADED_AT_UTC", pa.string()), ("OBJECT_URI", pa.string()),
                    ("SHA256", pa.string())])

def optional(get, **params):
    try:
        return get(Bucket=bucket, **params)
    except ClientError as error:
        if error.response["Error"]["Code"] in ("404", "NoSuchKey", "NotFound"):
            return None
        raise

def load_inventory():
    client_id = os.environ["POLARIS_CLIENT_ID"]
    secret = os.environ["POLARIS_CLIENT_SECRET"]
    rest = requests.Session()
    rest.trust_env = False
    rest.verify = ca
    token = rest.post(base + "/api/catalog/v1/oauth/tokens", auth=(client_id, secret),
                      data={"grant_type":"client_credentials","scope":"PRINCIPAL_ROLE:ALL"}, timeout=15)
    token.raise_for_status()
    rest.headers.update({"Authorization":"Bearer " + token.json()["access_token"], "Polaris-Realm":"POLARIS"})
    api = base + "/api/management/v1/catalogs"
    result = rest.get(api + "/native_catalog", timeout=15)
    if result.status_code == 404:
        # 신규 구축 시 같은 MinIO 창고를 사용하는 카탈로그를 등록한다.
        spec = {"name":"native_catalog","type":"INTERNAL","readOnly":False,
                "properties":{"default-base-location":"s3://iceberg-native-poc/iceberg"},
                "storageConfigInfo":{"storageType":"S3","allowedLocations":["s3://iceberg-native-poc"],
                                     "endpointInternal":endpoint,"pathStyleAccess":True,"region":"us-east-1"}}
        rest.post(api, json={"catalog":spec}, timeout=30).raise_for_status()
    else:
        result.raise_for_status()
        spec = result.json()
        spec = spec.get("catalog", spec)
        if (spec["storageConfigInfo"].get("endpointInternal") != endpoint
                or spec["properties"].get("default-base-location") != "s3://iceberg-native-poc/iceberg"):
            raise RuntimeError("Unexpected native_catalog storage endpoint")
    cat = load_catalog("lake", **{
        "type":"rest","uri":base+"/api/catalog","warehouse":"native_catalog",
        "credential":client_id+":"+secret,"scope":"PRINCIPAL_ROLE:ALL",
        "oauth2-server-uri":base+"/api/catalog/v1/oauth/tokens","ssl.cabundle":ca,
        "header.Polaris-Realm":"POLARIS","header.X-Iceberg-Access-Delegation":"",
        "s3.endpoint":endpoint,"s3.region":"us-east-1","s3.force-virtual-addressing":"false",
        "s3.access-key-id":os.environ["AWS_ACCESS_KEY_ID"],
        "s3.secret-access-key":os.environ["AWS_SECRET_ACCESS_KEY"],
        "py-io-impl":"pyiceberg.io.pyarrow.PyArrowFileIO"})
    cat.create_namespace_if_not_exists(name[0])
    if cat.table_exists(name):
        table = cat.load_table(name)
    else:
        saved = optional(s3.get_object, Key=pointer_key)
        if saved:
            uri = saved["Body"].read().decode().strip()
            if not uri.startswith(location+"/metadata/") or not uri.endswith(".metadata.json"):
                raise ValueError("Unexpected recovery metadata URI")
            table = cat.register_table(name, uri)
        else:
            files = s3.list_objects_v2(Bucket=bucket, Prefix=location.split(bucket+"/",1)[1]+"/", MaxKeys=1)
            if files["KeyCount"]:
                raise RuntimeError("Existing warehouse files: recover the last committed pointer first")
            # 원천을 복사하지 않고 파일 목록용 Iceberg 테이블을 등록한다.
            table = cat.create_table(name, schema=schema, location=location, properties={"format-version":"2"})
    if table.location().rstrip("/") != location or table.schema().as_arrow().names != schema.names:
        raise RuntimeError("Unexpected FILE_INVENTORY location or schema")
    return table

def read_source(key):
    file_name = key[len(prefix):]
    head = s3.head_object(Bucket=bucket, Key=key)
    digest = head["Metadata"].get("sha256", "")
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise ValueError(f"Missing source checksum: {key}")
    return {
        "FILE_NAME": file_name,
        "FILE_FORMAT": file_name.rsplit(".", 1)[1].upper(),
        "OBJECT_KEY": key,
        "SIZE_BYTES": head["ContentLength"],
        "UPLOADED_AT_UTC": head["LastModified"].astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "OBJECT_URI": "https://iceberg-native-poc.s3.us-east-1.amazonaws.com/" + quote(key),
        "SHA256": digest,
    }

s3 = boto3.client("s3", endpoint_url=endpoint, region_name="us-east-1", verify=ca,
                  config=Config(signature_version="s3v4",s3={"addressing_style":"path"},proxies={}))
with open(".file-inventory.lock","a") as lock:
    # 이 VM의 적재를 직렬화하고 같은 객체 키는 한 번만 커밋한다.
    fcntl.flock(lock, fcntl.LOCK_EX)
    # 전용 원천 경로를 열거한다. Iceberg 자체의 data/와 metadata/는 다른 경로에 있다.
    pages = s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix)
    keys = sorted(obj["Key"] for page in pages for obj in page.get("Contents", [])
                  if re.fullmatch(r"[A-Za-z0-9_-]+\.(csv|parquet)", obj["Key"][len(prefix):]))
    if not keys:
        raise SystemExit("No source objects")
    table = load_inventory()
    prior = table.scan().to_arrow().to_pylist()
    known = {r["OBJECT_KEY"]:r for r in prior}
    if len(known) != len(prior):
        raise RuntimeError("Duplicate object keys in inventory")
    added = []
    previous_sample_keys = []
    for key in keys:
        row = read_source(key)
        old = known.get(row["OBJECT_KEY"])
        if old is None:
            added.append(row)
            # 구판의 같은 샘플만 다음 스냅샷에서 교체한다. 이전 객체와 스냅샷은 보존된다.
            name_in_batch = row["FILE_NAME"]
            previous_key = source_root + name_in_batch
            if previous_key in known and re.fullmatch(r"orders_(?:0[1-3][.]csv|0[45][.]parquet)", name_in_batch):
                previous_sample_keys.append(previous_key)
        elif old != row:
            raise RuntimeError(f"Catalog row differs: {key}")
    if added:
        batch = pa.Table.from_pylist(added, schema=schema)
        if previous_sample_keys:
            table.overwrite(batch, overwrite_filter=In("OBJECT_KEY", previous_sample_keys))
        else:
            table.append(batch)
    table.refresh()
    # 성공한 커밋의 메타데이터 위치만 보관한다. 재실행 시 최신 포인터를 보완한다.
    uri = table.metadata_location
    saved = optional(s3.get_object, Key=pointer_key)
    if not saved or saved["Body"].read().decode().strip() != uri:
        s3.put_object(Bucket=bucket, Key=pointer_key, Body=(uri+"\n").encode())
    print("SOURCES", len(keys), "WRITTEN_ROWS", len(added), "INVENTORY_ROWS", table.scan().count())
    print("SNAPSHOT", table.current_snapshot().snapshot_id)
    print("METADATA", uri)
PY
```
```text
SOURCES 5 WRITTEN_ROWS 5 INVENTORY_ROWS 5
SNAPSHOT 231401514288252026
METADATA s3://iceberg-native-poc/iceberg/NATIVE_POC/FILE_INVENTORY/metadata/00002-81bef3c6-0755-419e-bbd2-88696a889284.metadata.json
```

같은 객체 5개로 다시 실행한 결과다.

```text
SOURCES 5 WRITTEN_ROWS 0 INVENTORY_ROWS 5
SNAPSHOT 231401514288252026
METADATA s3://iceberg-native-poc/iceberg/NATIVE_POC/FILE_INVENTORY/metadata/00002-81bef3c6-0755-419e-bbd2-88696a889284.metadata.json
```

<a id="inventory-mount"></a>

### 6-2. Polaris 카탈로그 → Oracle 파일 목록 조회 파이프라인

DB서버 VM `db-26-2`에서 진행한다. [Polaris 읽기 전용 키 발급](#polaris-client-secret) → [DBA의 패키지·Wallet·권한 구성](#oracle) → [IBG_POC의 자격 증명 등록](#code-credentials) → [카탈로그 마운트](#code-02-mount) 순서로 진행한다. 마지막으로 방금 커밋한 파일 목록을 읽는 뷰를 만든다.

<a id="polaris-client-secret"></a>

#### Polaris에서 Oracle 전용 OAuth client ID·secret 발급

`oracle_iceberg_reader`는 이 실습에서 **새로 만들 Polaris principal의 이름**입니다. 관리자가 이 이름으로 principal을 생성하면 Polaris가 OAuth `clientId`와 `clientSecret`을 발급합니다. 이름과 발급된 `clientId`는 서로 다른 값입니다. [Apache Polaris 1.6 Management API](https://github.com/apache/polaris/blob/apache-polaris-1.6.0/spec/polaris-management-service.yml)

| 값 | 어디서 얻는가 | 어디에 사용하는가 |
| --- | --- | --- |
| 관리자 client ID와 secret | Polaris 구축자가 보관한 관리용 자격 증명 | 아래 발급·권한 부여 명령에서만 쓰는 관리자 Bearer 토큰을 받습니다. |
| Oracle 전용 `clientId`와 `clientSecret` | 아래 `POST /principals`의 생성 응답 | SQL*Plus의 `polaris_id`와 `polaris_secret`에 입력합니다. `DBMS_SHARE`가 이를 `NATIVE_POLARIS_SERVICE_CRED`에 등록합니다. |
| Oracle 전용 Bearer 토큰 | Polaris 토큰 엔드포인트가 위 두 값으로 발급 | Oracle이 `DBMS_CATALOG`의 카탈로그·테이블 조회를 인증합니다. SQL*Plus에서 직접 토큰을 입력할 필요는 없습니다. |
| MinIO 읽기 access key ID와 secret key | 5-1에서 버킷 읽기 정책을 연결한 MinIO 계정 | `DBMS_CLOUD.CREATE_CREDENTIAL`로 `NATIVE_MINIO_CRED`에 등록합니다. Oracle이 MinIO의 객체를 읽을 때 S3 요청에 서명합니다. |

앞 단계에서 커밋한 파일 목록 테이블의 읽기 권한을 설정한다. DB서버 VM `db-26-2`의 **별도 Bash 터미널**에서 OS 계정 `oracle`로 진행합니다. 이 터미널의 `curl`과 `jq`를 사용합니다. 모든 API 호출은 사설 DNS와 내부 CA로 Polaris HTTPS 443에 연결합니다.

```bash
set -o pipefail
umask 077
polaris_url=https://polaris-443.native-iceberg.test
https() {
    curl --fail --silent --show-error --noproxy '*' \
        --cacert /home/oracle/native-iceberg-poc/certs/native-poc-ca.crt "$@"
}
```

관리자 client ID를 입력합니다. **관리자 자격 증명**에는 2-1에서 Polaris를 처음 구성할 때 보관한 값 또는 운영자가 제공한 발급 권한이 있는 계정을 사용합니다.

> **키 위치**　검증 VM `aiagent`의 `/etc/polaris/bootstrap/polaris-auth.env`에서 관리자 ID는 `POLARIS_ROOT_CLIENT_ID`, secret은 `POLARIS_ROOT_CLIENT_SECRET`를 사용한다.

```bash
read -rp 'Polaris 관리자 client ID: ' admin_id
```

다음을 실행하면 `curl`이 관리자 secret을 숨겨 입력받습니다. 받은 관리자 토큰은 현재 셸의 `admin_token`에 보관됩니다.

> **secret 입력**　아래 `curl`의 암호 프롬프트에는 `aiagent`의 `/etc/polaris/bootstrap/polaris-auth.env`에 있는 `POLARIS_ROOT_CLIENT_SECRET` 값을 입력한다.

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

##### 읽기 권한 연결과 발급 결과 조회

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

카탈로그 설정·목록·메타데이터와 테이블을 읽을 수 있도록 `iceberg_reader`에 권한을 부여합니다. 범위는 `native_catalog` 전체입니다. 이어서 이 역할을 `oracle_reader_role`에, `oracle_reader_role`을 `oracle_iceberg_reader`에 연결합니다. MinIO의 버킷 읽기 권한에는 [데이터 준비에서 연결한 Reader 정책](#minio-reader)을 사용합니다.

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

**Oracle에 전달할 두 값**을 본인만 보는 터미널에서 아래처럼 각각 확인합니다. 새 터미널이라면 `key_file`에 키 생성 시 기록한 발급 파일의 절대 경로를 먼저 지정합니다.

```bash
# SQL*Plus의 polaris_id에 입력할 값
jq -er '.credentials.clientId' "$key_file"
```

```bash
# SQL*Plus의 polaris_secret에 입력할 값
jq -er '.credentials.clientSecret' "$key_file"
```

**새 키로 FILE_INVENTORY 읽기를 검증합니다.** 아래 명령이 비밀번호를 물으면 방금 확인한 **Oracle 전용 secret**을 입력합니다. `PRINCIPAL_ROLE:ALL`은 이 principal에 연결한 역할을 활성화합니다. 이 토큰으로 테이블의 `metadata-location`이 출력되면 발급한 키와 읽기 권한이 함께 작동한 것입니다.

> **키 위치**　`db-26-2`에서 이번 발급 명령이 출력한 `발급 파일` 경로(`$key_file`)를 사용한다. 이 JSON의 `.credentials.clientSecret`이 아래 암호 프롬프트에 입력할 값이다.

```bash
reader_token=$(https --user "$(jq -er '.credentials.clientId' "$key_file")" \
    -d 'grant_type=client_credentials&scope=PRINCIPAL_ROLE%3AALL' \
    "$polaris_url/api/catalog/v1/oauth/tokens" | jq -er '.access_token')
```

```bash
printf 'Authorization: Bearer %s\n' "$reader_token" |
    https -H @- -H 'Polaris-Realm: POLARIS' \
        "$polaris_url/api/catalog/v1/native_catalog/namespaces/NATIVE_POC/tables/FILE_INVENTORY" |
    jq -er '."metadata-location"'
unset reader_token admin_token
```

이 PoC의 Polaris 메타스토어는 `in-memory`이고 기존 부팅 복구 대상은 카탈로그와 예제 테이블입니다. 새 principal과 역할을 계속 운영하려면 이를 보존하는 영속 메타스토어 또는 복구 절차를 준비합니다. 현재 구성에서 재시작으로 principal이 사라지면 키와 역할을 다시 만들고 Oracle 자격 증명도 갱신합니다.

<a id="oracle"></a>
<a id="src-dba"></a>

#### Oracle DB 구성 · SYSDBA

**구성 서버**　DB서버 VM `db-26-2` · 공인 IP `***.***.***.***` · 내부 IP `10.0.19.2`. SQL*Plus에 접속한 뒤 각 단계의 SQL 블록을 위에서 아래로 실행합니다.

| 작업 | 실행 계정과 위치 | 확인할 결과 |
| --- | --- | --- |
| 패키지와 Wallet 확인 | `SYS AS SYSDBA` · `CDB$ROOT`와 `ORCLPDB2` | 세 패키지가 `VALID`이고 두 컨테이너의 Wallet 경로를 확인할 수 있습니다. |
| 실습 계정과 로그 디렉터리 구성 | `SYS AS SYSDBA` · `ORCLPDB2` | `IBG_POC`가 패키지를 실행하고 전용 디렉터리에 로그를 쓸 수 있습니다. |
| HTTPS 권한 구성 | `SYS AS SYSDBA` · 루트, 이어서 PDB | Polaris·MinIO 세 호스트에 대해 루트는 서비스 계정, PDB는 서비스 계정과 `IBG_POC`의 443 권한이 보입니다. |

DB서버 VM의 OS 계정 `oracle`로 새 터미널을 열어 다음 DBA 작업을 진행한다.

<a id="code-00-preflight"></a>

##### Oracle Data Studio 설치와 패키지 확인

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

**패키지가 없는 신규 CDB**에서는 별도 `oracle` Bash 셸에서 Oracle Home의 `catcon.pl`을 사용한다. DBMS_CLOUD 계열을 먼저 설치·검증한 뒤 Data Studio를 설치한다. 아래 파일명 세 개는 Oracle 26ai(23.26.2 이상) 배포본의 설치 입력이다. 명령마다 SYS 암호 프롬프트에 응답하고, 종료 상태와 해당 단계의 로그를 확인한 다음 진행한다. 여러 PDB의 열림 상태에 영향을 줄 수 있는 CDB 설치 작업이다. [DBMS_CLOUD 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/installing-dbms_cloud.html) · [Data Studio 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/data-studio-family-packages.html)

```bash
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
admin="$ORACLE_HOME/rdbms/admin"
logs=$(mktemp -d /tmp/iceberg-catcon.XXXXXXXX)
printf '설치 로그 디렉터리: %s\n' "$logs"
ls -l "$admin"/{catcon.pl,catclouduser.sql,dbms_cloud_install.sql,data_studio_install.sql}
```

```bash
# 공통 스키마 설치
"$ORACLE_HOME/perl/bin/perl" "$admin/catcon.pl" -u SYS -force_pdb_mode 'READ WRITE' \
    -b catclouduser -d "$admin" -l "$logs" catclouduser.sql
```

```bash
# DBMS_CLOUD 패키지 설치
"$ORACLE_HOME/perl/bin/perl" "$admin/catcon.pl" -u SYS -force_pdb_mode 'READ WRITE' \
    -b dbms_cloud_install -d "$admin" -l "$logs" dbms_cloud_install.sql
```

SQL*Plus에서 위 상태 조회를 다시 실행해 루트와 PDB의 `DBMS_CLOUD`가 모두 `VALID`인지 확인한다. 이미 DBMS_CLOUD가 설치된 환경은 이 단계부터 진행할 수 있다.

```bash
# Data Studio 설치
"$ORACLE_HOME/perl/bin/perl" "$admin/catcon.pl" -u SYS -force_pdb_mode 'READ WRITE' \
    -b data_studio_install -d "$admin" -l "$logs" data_studio_install.sql
```

SQL*Plus에서 위의 패키지 상태 조회를 다시 실행해 CDB와 PDB에서 `DBMS_CLOUD`, `DBMS_CATALOG`, `DBMS_SHARE`의 명세와 본문이 모두 `VALID`인지 확인한다.

<a id="code-wallet"></a>

##### HTTPS Wallet과 외부 테이블 로그 디렉터리 준비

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
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export PATH="$ORACLE_HOME/bin:$PATH"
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

##### ORCLPDB2의 실습 사용자와 권한 구성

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

##### 루트와 PDB의 HTTPS 권한 구성

Oracle이 접속하는 목적지는 **Polaris 이름 하나와 MinIO 버킷 이름 두 개**입니다. Oracle ACL의 권한명은 `HTTP`이고, 아래 SQL은 세 호스트의 TCP 443에 적용합니다. 일치하는 기존 ACE의 중복 권한은 Oracle이 건너뜁니다. [Oracle DBMS_NETWORK_ACL_ADMIN](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/DBMS_NETWORK_ACL_ADMIN.html)

###### CDB$ROOT · 공통 서비스 계정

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
```text
PRINCIPAL                      HOST                                                         LOWER_PORT UPPER_PORT PRIVILEGE
------------------------------ ------------------------------------------------------------ ---------- ---------- ------------------------------
C##CLOUD$SERVICE               iceberg-native-poc.s3.amazonaws.com                                 443        443 HTTP
C##CLOUD$SERVICE               iceberg-native-poc.s3.us-east-1.amazonaws.com                       443        443 HTTP
C##CLOUD$SERVICE               polaris-443.native-iceberg.test                                     443        443 HTTP
```

###### ORCLPDB2 · 공통 서비스 계정과 IBG_POC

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
```text
PRINCIPAL                      HOST                                                         LOWER_PORT UPPER_PORT PRIVILEGE
------------------------------ ------------------------------------------------------------ ---------- ---------- ------------------------------
C##CLOUD$SERVICE               iceberg-native-poc.s3.amazonaws.com                                 443        443 HTTP
C##CLOUD$SERVICE               iceberg-native-poc.s3.us-east-1.amazonaws.com                       443        443 HTTP
C##CLOUD$SERVICE               polaris-443.native-iceberg.test                                     443        443 HTTP
IBG_POC                        iceberg-native-poc.s3.amazonaws.com                                 443        443 HTTP
IBG_POC                        iceberg-native-poc.s3.us-east-1.amazonaws.com                       443        443 HTTP
IBG_POC                        polaris-443.native-iceberg.test                                     443        443 HTTP

6 행이 선택되었습니다.
```

<a id="datapump"></a>

##### CSV 외부 테이블용 DATA_PUMP_DIR 권한

DB서버 VM의 같은 SYSDBA 세션에서 진행한다. 이 PDB에서는 CSV 외부 테이블의 로그 위치를 `ICEBERG_LAB_LOG`로 지정해도 `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`이 `DATA_PUMP_DIR` 접근 권한을 검사한다. 권한이 없으면 `ORA-06564`가 발생한다.

<a id="code-05-data-pump-dir"></a>

###### PDB의 기본 디렉터리와 권한 확인

```sql
-- SYSDBA 세션에서 ORCLPDB2의 기존 디렉터리와 권한을 확인한다.
SET LINESIZE 160 PAGESIZE 100
COLUMN directory_name FORMAT A18
COLUMN directory_path FORMAT A85
ALTER SESSION SET CONTAINER = ORCLPDB2;
```
```text
세션이 변경되었습니다.
```

```sql
SHOW CON_NAME
```
```text
CON_NAME
------------------------------
ORCLPDB2
```

```sql
SELECT directory_name, directory_path FROM dba_directories WHERE directory_name = 'DATA_PUMP_DIR';
```
```text
DIRECTORY_NAME     DIRECTORY_PATH
------------------ -------------------------------------------------------------------------------------
DATA_PUMP_DIR      /home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051
```

```sql
SELECT grantee, privilege FROM dba_tab_privs
WHERE type = 'DIRECTORY' AND table_name = 'DATA_PUMP_DIR' AND grantee = 'IBG_POC'
ORDER BY privilege;
```
```text
GRANTEE
----------------------------------------------------------------------------------------------------------------------------------------------------------------
PRIVILEGE
------------------------------
IBG_POC
READ

IBG_POC
WRITE
```

검증 PDB에는 `DATA_PUMP_DIR`이 이미 있다. 새 PDB에서 조회 결과가 0행일 때는 먼저 OS 디렉터리를 준비한다. 아래 DDL의 경로는 검증용 `ORCLPDB2`의 실제 경로이며 새 PDB에서는 그 PDB에 준비한 경로를 쓴다. [Oracle CREATE DIRECTORY](https://docs.oracle.com/en/database/oracle/oracle-database/26/sqlrf/CREATE-DIRECTORY.html)

```sql
-- 디렉터리 객체가 없는 경우에만 실행
CREATE DIRECTORY DATA_PUMP_DIR AS '/home/oracle/app/admin/orcl/dpdump/5FF997B8F3F89C7BE0630213000A3051';
```

CSV 연결에 사용할 기본 디렉터리의 기존 파일 용도를 확인하고, `IBG_POC`에 읽기·쓰기를 허용할 때 실행한다.

```sql
GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
SELECT grantee, privilege FROM dba_tab_privs
WHERE type = 'DIRECTORY' AND table_name = 'DATA_PUMP_DIR' AND grantee = 'IBG_POC';
```

<a id="queries"></a>
<a id="src-sql"></a>

<a id="live-sql"></a>

#### Oracle 자격 증명과 카탈로그 마운트

DB서버 VM `db-26-2`에서 `IBG_POC`로 `ORCLPDB2`에 직접 접속합니다. 접속 직후 사용자와 컨테이너를 확인합니다.

##### SQL*Plus로 ORCLPDB2 접속

새 터미널에서는 OS 계정 `oracle`의 Bash에서 환경을 설정합니다. 이미 SQL*Plus에서 DBA 작업을 마쳤다면 아래 `CONNECT`부터 실행합니다.

```bash
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus /nolog
```

`SQL>`에서 다음 명령을 실행하고 암호 프롬프트에 `IBG_POC`의 비밀번호를 입력합니다.

```sql
CONNECT IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
```

`orclpdb2` TNS 별칭이 등록된 환경은 Bash에서 `tnsping orclpdb2`로 별칭을 확인한 뒤 `sqlplus IBG_POC@orclpdb2`로도 접속할 수 있습니다. 접속한 세션에서 사용자와 컨테이너를 확인합니다.

```sql
SHOW USER
SHOW CON_NAME
```

결과는 각각 `IBG_POC`와 `ORCLPDB2`입니다.

<a id="credential-status"></a>

##### 자격 증명과 마운트 확인

신규 구축이나 마운트 점검 시에는 같은 `IBG_POC` 세션에서 다음을 조회합니다.

```sql
SELECT credential_name, enabled
FROM user_credentials
WHERE credential_name IN ('NATIVE_POLARIS_SERVICE_CRED', 'NATIVE_MINIO_CRED');
```
```text
CREDENTIAL_NAME                ENABLED
------------------------------ ---------------
NATIVE_MINIO_CRED              TRUE
NATIVE_POLARIS_SERVICE_CRED    TRUE
```

```sql
SELECT catalog_name, is_enabled
FROM user_mounted_catalogs
WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
```
```text
CATALOG_NAME                   IS_ENABLE
------------------------------ ---------
MINIO_NATIVE_ONPREM            YES
```

새 환경에서 조회 결과가 없으면 아래 [자격 증명 등록](#code-credentials)부터 진행합니다. 자격 증명 두 개가 이미 활성화되어 있으면 [카탈로그 마운트](#code-02-mount)로, `MINIO_NATIVE_ONPREM`까지 활성화되어 있으면 [파일 목록 뷰 생성](#inventory-view)로 이동합니다.

<a id="code-credentials"></a>

##### SQL*Plus에 Polaris와 MinIO 자격 증명 등록

[6-2에서 발급한 Polaris client ID·secret](#polaris-client-secret)과 [5-1의 MinIO reader ID·secret](#storage-keys)을 준비한다.

**DB서버 VM `db-26-2`의 `IBG_POC@ORCLPDB2` SQL*Plus 세션에서 진행합니다.** 아래 입력은 신규 Oracle Credential을 만들 때 사용합니다. 다음 PL/SQL은 이미 있는 Credential을 유지하므로 발급 실습만으로 기존 마운트의 키가 바뀌지는 않습니다.

```sql
SET ECHO OFF
SET VERIFY OFF
SET HISTORY OFF
SET DEFINE ON
SPOOL OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
```

검증 DB에는 `NATIVE_POLARIS_SERVICE_CRED`와 `NATIVE_MINIO_CRED`가 모두 `ENABLED=TRUE`로 등록되어 있습니다. 이 경우 [카탈로그 마운트 확인](#code-02-mount)으로 이동합니다. 신규 등록 시 아래 명령을 한 블록씩 실행합니다. 새 MinIO Reader를 만든 환경에서는 5-1에서 보관한 키를 사용합니다.

<a id="polaris-client-id"></a>

**기존 DB에 등록된 client ID 조회.** `IBG_POC@ORCLPDB2`의 SQL*Plus에서 실행합니다. 이 PoC에서는 토큰 갱신용 Credential의 `USERNAME`이 Polaris OAuth client ID입니다.

```sql
SELECT username AS polaris_client_id
FROM user_credentials
WHERE credential_name = 'NATIVE_POLARIS_SERVICE_CRED$TOKEN_REFRESH_CRED';
```
```text
POLARIS_CLIENT_ID
------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
native-polaris-root
```

검증 VM에서는 조회된 ID가 Polaris의 `root` principal에 발급된 client ID와 일치합니다. `NATIVE_POLARIS_SERVICE_CRED`가 이미 활성화된 상태에서 기존 카탈로그를 조회할 때는 아래 `ACCEPT` 입력을 건너뜁니다.

1. **신규 Reader의 client ID 입력.** [Oracle 전용 Polaris 키 발급](#polaris-client-secret)을 마친 `db-26-2`의 같은 Bash 셸에서 다음을 실행합니다. `$key_file`은 발급 명령이 출력한 `oracle_iceberg_reader.json` 파일의 전체 경로입니다.

```bash
jq -er '.credentials.clientId' "$key_file"
```

출력된 ID를 SQL*Plus의 다음 프롬프트에 입력합니다.

```sql
ACCEPT polaris_id CHAR PROMPT 'Polaris OAuth client ID: ' HIDE
```

2. Polaris OAuth secret은 `db-26-2`의 `/home/oracle/polaris-reader.<생성된 접미사>/oracle_iceberg_reader.json`에서 `.credentials.clientSecret`을 입력합니다. 정확한 파일명은 키 발급 명령이 출력한 `발급 파일` 경로를 사용합니다.

```sql
ACCEPT polaris_secret CHAR PROMPT 'Polaris OAuth client secret: ' HIDE
```

3. MinIO Reader ID는 검증 VM `ai-platform`의 `/home/opc/native-iceberg-poc/config/s3-test.env`에서 `TEST_ACCESS_KEY`를 입력합니다.

```sql
ACCEPT minio_id CHAR PROMPT 'MinIO read access key ID: ' HIDE
```

4. MinIO Reader secret은 검증 VM `ai-platform`의 `/home/opc/native-iceberg-poc/config/s3-test.env`에서 `TEST_SECRET_KEY`를 입력합니다.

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
```text
CREDENTIAL_NAME                ENABLED
------------------------------ ---------------
NATIVE_MINIO_CRED              TRUE
NATIVE_POLARIS_SERVICE_CRED    TRUE
```

<a id="code-02-mount"></a>

##### Iceberg REST 카탈로그 마운트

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

마운트가 활성 상태이고 테이블 목록에 `NATIVE_POC / FILE_INVENTORY`가 나오는지 확인합니다. 이어서 같은 세션에서 테이블을 직접 조회합니다.

```sql
SELECT catalog_name, catalog_type, is_enabled FROM user_mounted_catalogs WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
```
```text
CATALOG_NAME                   CATALOG_TYPE                                                                               IS_ENABLE
------------------------------ ------------------------------------------------------------------------------------------ ---------
MINIO_NATIVE_ONPREM            ICEBERG                                                                                    YES
```

```sql
SELECT owner, table_name FROM TABLE(DBMS_CATALOG.GET_TABLES('MINIO_NATIVE_ONPREM'));
```
```text
OWNER
------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
TABLE_NAME
------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
NATIVE_POC
ACCESS_TEST

NATIVE_POC
FILE_INVENTORY
```

<a id="catalog-direct-select"></a>

#### REST 카탈로그 직접 조회 · SELECT * FROM 테이블@카탈로그

`IBG_POC@ORCLPDB2`의 SQL*Plus에서 마운트 직후 실행한다. `NATIVE_POC`는 Polaris 네임스페이스, `MINIO_NATIVE_ONPREM`은 Oracle에 마운트한 카탈로그 이름이다. 이 시점부터 로컬 뷰를 만들기 전에도 테이블을 직접 조회할 수 있다. [Oracle 26ai의 마운트된 카탈로그 조회 구문](https://docs.oracle.com/en/database/oracle/oracle-database/26/lkhse/Query-a-Mounted-Catalog-Table.html)

**카탈로그 테이블 목록**

```sql
SET LINESIZE 120 PAGESIZE 100 TAB OFF FEEDBACK OFF
COLUMN owner FORMAT A14
COLUMN table_name FORMAT A18
SELECT owner, table_name
FROM all_tables@MINIO_NATIVE_ONPREM
WHERE owner = 'NATIVE_POC'
ORDER BY table_name;
```
```text
OWNER          TABLE_NAME
-------------- ------------------
NATIVE_POC     ACCESS_TEST
NATIVE_POC     FILE_INVENTORY
```

검증 VM에는 추가 실습용 `ACCESS_TEST`도 등록되어 있다. 원천 파일 실습에서 생성한 테이블은 `FILE_INVENTORY`다.

**FILE_INVENTORY의 전체 열과 파일 5개 조회**

```sql
SET LINESIZE 360 PAGESIZE 100 TAB OFF FEEDBACK OFF
COLUMN file_name FORMAT A17
COLUMN file_format FORMAT A11
COLUMN object_key FORMAT A60
COLUMN size_bytes FORMAT 9999999999
COLUMN uploaded_at_utc FORMAT A20
COLUMN object_uri FORMAT A115
COLUMN sha256 FORMAT A64
SELECT *
FROM NATIVE_POC.FILE_INVENTORY@MINIO_NATIVE_ONPREM
ORDER BY file_name;
```
```text
FILE_NAME         FILE_FORMAT OBJECT_KEY                                                    SIZE_BYTES UPLOADED_AT_UTC      OBJECT_URI                                                                                                          SHA256
----------------- ----------- ------------------------------------------------------------ ----------- -------------------- ------------------------------------------------------------------------------------------------------------------- ----------------------------------------------------------------
orders_01.csv     CSV         iceberg/incoming/file-inventory/30-orders/orders_01.csv              427 2026-12-11T05:13:10Z https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/incoming/file-inventory/30-orders/orders_01.csv       6f39a71cf765dbbada93e076ddce807942472a3113bc8b4a3a1b52c63692e028
orders_02.csv     CSV         iceberg/incoming/file-inventory/30-orders/orders_02.csv              422 2026-12-11T05:13:10Z https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/incoming/file-inventory/30-orders/orders_02.csv       7a98e1920cc6c3b105f041a80971af78b9f0a1b13d85be9210ddd57e2d1d4b1d
orders_03.csv     CSV         iceberg/incoming/file-inventory/30-orders/orders_03.csv              423 2026-12-11T05:13:10Z https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/incoming/file-inventory/30-orders/orders_03.csv       fcf3a426c34bdb966bdb0f763e62a00c6d3ae8d9453cd515f622b62690b6ae46
orders_04.parquet PARQUET     iceberg/incoming/file-inventory/30-orders/orders_04.parquet         1369 2026-12-11T05:13:10Z https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/incoming/file-inventory/30-orders/orders_04.parquet   5b11b31fddcf0a63dd61809994dc438324c71a56550b2a6f562bf44df9758927
orders_05.parquet PARQUET     iceberg/incoming/file-inventory/30-orders/orders_05.parquet         1369 2026-12-11T05:13:10Z https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/incoming/file-inventory/30-orders/orders_05.parquet   f42584f1ea7668299653b5e0bf224502c8fe3bffb675ff06b9d5ee16e69f1ed9
```

이 마운트에서는 `FILE_INVENTORY@MINIO_NATIVE_ONPREM`으로 스키마를 생략하면 `ORA-00942`가 발생한다. 위와 같이 `NATIVE_POC.FILE_INVENTORY@MINIO_NATIVE_ONPREM`을 사용한다.

<a id="inventory-view"></a>

#### FILE_INVENTORY를 Oracle 뷰로 연결

같은 `IBG_POC@ORCLPDB2` 세션에서 처음 한 번 실행한다. 이 뷰를 조회하면 Oracle이 현재 Polaris 스냅샷을 확인하고 MinIO에서 파일 목록을 읽는다.

```sql
SHOW USER
SHOW CON_NAME
-- IBG_POC / ORCLPDB2에서 처음 한 번 실행한다.
DECLARE
  inventory_select CLOB;
BEGIN
  inventory_select := DBMS_CATALOG.GENERATE_TABLE_SELECT(
    catalog_name => 'MINIO_NATIVE_ONPREM',
    schema_name  => 'NATIVE_POC',
    table_name   => 'FILE_INVENTORY');
  EXECUTE IMMEDIATE 'CREATE VIEW V_FILE_INVENTORY AS ' || inventory_select;
END;
/
```

<a id="inventory-csv"></a>

### 6-3. MinIO 원천 파일 → Oracle CSV 본문 조회 파이프라인

**실행 서버**　DB서버 VM `db-26-2`. `V_FILE_INVENTORY`에서 선택한 CSV의 `OBJECT_URI`를 `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`에 전달한다. 외부 테이블 `XT_INVENTORY_CSV`는 선택한 파일 하나를 가리킨다. SQL에서 이 테이블을 읽으면 Oracle이 MinIO에 서명한 HTTPS GET을 보내 주문 행을 반환한다. [Oracle DBMS_CLOUD](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_cloud.html)

**사설 DNS**는 URI의 호스트 `iceberg-native-poc.s3.us-east-1.amazonaws.com`에 MinIO 사설 IP `10.0.163.202`를 응답한다. URI의 버킷 이름·경로와 TLS 호스트명은 유지된다. DB VM에서 `getent ahostsv4`로 버킷이 이 주소에만 해석되는지 확인한다. [사설 DNS 구성](#dns)

신규 환경에서는 같은 `IBG_POC@ORCLPDB2` 세션에서 다음 블록을 처음 한 번 실행한다. 이전 샘플로 외부 테이블을 이미 만든 경우에는 아래의 [기존 외부 테이블 경로 변경](#inventory-update-location)을 실행한다. [DBA의 DATA_PUMP_DIR 설정](#datapump)에서 부여한 디렉터리 권한을 사용한다.

```sql
-- 목록에서 선택한 CSV의 실제 HTTPS URI를 사용해 외부 테이블을 한 번 생성한다.
DECLARE
  csv_uri VARCHAR2(4000);
BEGIN
  SELECT object_uri INTO csv_uri
  FROM v_file_inventory
  WHERE file_name = 'orders_01.csv' AND file_format = 'CSV'
    AND object_uri = 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/' || object_key
    AND object_key = 'iceberg/incoming/file-inventory/30-orders/' || file_name;

  DBMS_CLOUD.CREATE_EXTERNAL_TABLE(
    table_name      => 'XT_INVENTORY_CSV',
    credential_name => 'NATIVE_MINIO_CRED',
    file_uri_list   => csv_uri,
    column_list     => 'ORDER_ID NUMBER, PRODUCT VARCHAR2(40), QUANTITY NUMBER',
    format          => JSON_OBJECT('type' VALUE 'csv', 'skipheaders' VALUE 1,
                                   'delimiter' VALUE ',', 'logdir' VALUE 'ICEBERG_LAB_LOG'));
END;
/
```

<a id="inventory-update-location"></a>

#### 기존 외부 테이블 경로 변경 (이전 샘플 사용 시)

구판의 `XT_INVENTORY_CSV`를 사용하는 경우 파일 목록을 갱신한 뒤 `orders_01.csv`의 새 URI를 연결한다.

```sql
ALTER TABLE XT_INVENTORY_CSV LOCATION ('https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/incoming/file-inventory/30-orders/orders_01.csv');
```

<a id="inventory-query"></a>

## 7. 조회

**계정과 위치**　DB서버 VM `db-26-2`의 SQL*Plus, `IBG_POC@ORCLPDB2`. 파일 수는 `V_FILE_INVENTORY`에서, 주문 건수와 수량은 `XT_INVENTORY_CSV`에서 집계한다.

파일 목록을 마운트 이름으로 조회할 때는 [REST 카탈로그 직접 조회](#catalog-direct-select)를 실행한다. CSV 외부 테이블을 만들었으면 현재 SQL*Plus 세션을 사용한다. 이미 구성된 VM에서 조회만 실행할 때는 다음과 같이 접속해 비밀번호를 입력한다.

```bash
sudo -iu oracle
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -L IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
```

```sql
set tab off feedback off linesize 150 pagesize 100
column file_name format a18
column file_format format a11
column uploaded_at_utc format a20
column product format a12
```

### 파일별 메타정보

```sql
select file_name, file_format, size_bytes, uploaded_at_utc from v_file_inventory order by file_name;
```
```text
FILE_NAME          FILE_FORMAT SIZE_BYTES UPLOADED_AT_UTC
------------------ ----------- ---------- --------------------
orders_01.csv      CSV                427 2026-12-11T05:13:10Z
orders_02.csv      CSV                422 2026-12-11T05:13:10Z
orders_03.csv      CSV                423 2026-12-11T05:13:10Z
orders_04.parquet  PARQUET           1369 2026-12-11T05:13:10Z
orders_05.parquet  PARQUET           1369 2026-12-11T05:13:10Z
```

### 파일 형식별 개수와 총 바이트

```sql
select file_format, count(*) as file_count, sum(size_bytes) as total_bytes from v_file_inventory group by file_format order by file_format;
```
```text
FILE_FORMAT FILE_COUNT TOTAL_BYTES
----------- ---------- -----------
CSV                  3        1272
PARQUET              2        2738
```

### 선택한 CSV의 원문

```sql
COLUMN csv_text FORMAT A70
SELECT UTL_RAW.CAST_TO_VARCHAR2(DBMS_LOB.SUBSTR(
         DBMS_CLOUD.GET_OBJECT('NATIVE_MINIO_CRED', object_uri), 2000, 1)) AS csv_text
FROM v_file_inventory
WHERE file_name = 'orders_01.csv' AND file_format = 'CSV';
```
```text
CSV_TEXT
----------------------------------------------------------------------
order_id,product,quantity
1001,NOTEBOOK,2
1002,PEN,5
1003,FOLDER,3
1012,NOTEBOOK,1
1013,PEN,2
1014,FOLDER,3
1015,PENCIL,4
1016,RULER,5
1017,ERASER,6
1018,CLIP,7
1019,TAPE,8
1020,PAPER,9
1021,CARD,1
1022,LABEL,2
1023,MARKER,3
1024,BINDER,4
1025,NOTEBOOK,5
1026,PEN,6
1027,FOLDER,7
1028,PENCIL,8
1029,RULER,9
1030,ERASER,1
1031,CLIP,2
1032,TAPE,3
1033,PAPER,4
1034,CARD,5
1035,LABEL,6
1036,MARKER,7
1037,BINDER,8
1038,NOTEBOOK,9
```

### 선택한 CSV의 주문 행

```sql
select order_id, product, quantity from xt_inventory_csv order by order_id;
```
```text
  ORDER_ID PRODUCT        QUANTITY
---------- ------------ ----------
      1001 NOTEBOOK              2
      1002 PEN                   5
      1003 FOLDER                3
      1012 NOTEBOOK              1
      1013 PEN                   2
      1014 FOLDER                3
      1015 PENCIL                4
      1016 RULER                 5
      1017 ERASER                6
      1018 CLIP                  7
      1019 TAPE                  8
      1020 PAPER                 9
      1021 CARD                  1
      1022 LABEL                 2
      1023 MARKER                3
      1024 BINDER                4
      1025 NOTEBOOK              5
      1026 PEN                   6
      1027 FOLDER                7
      1028 PENCIL                8
      1029 RULER                 9
      1030 ERASER                1
      1031 CLIP                  2
      1032 TAPE                  3
      1033 PAPER                 4
      1034 CARD                  5
      1035 LABEL                 6
      1036 MARKER                7
      1037 BINDER                8
      1038 NOTEBOOK              9
```

### 선택한 CSV의 주문 건수와 수량 합계

```sql
select count(*) as order_count, sum(quantity) as total_quantity from xt_inventory_csv;
```
```text
ORDER_COUNT TOTAL_QUANTITY
----------- --------------
         30            145
```

<a id="troubleshooting"></a>

### 어느 단계에서 실패했는지 확인하기

DNS 요청을 확인하려면 Polaris VM의 별도 터미널에서 다음 명령을 실행한 후 DB서버 VM에서 위의 파일 목록 또는 CSV 조회를 반복한다. 확인이 끝나면 `Ctrl+C`로 캡처를 종료한다.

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
| 카탈로그 목록은 보이지만 파일 조회 실패 | 파일 목록의 `OBJECT_URI`에 있는 리전 URL로 `DBMS_CLOUD.GET_OBJECT`를 확인하고 같은 시각의 MinIO 요청 호스트·상태 코드와 대조 |
| 외부 테이블 생성에서 `ORA-06564` | [객체와 뷰](#views)의 로그 디렉터리와 권한 확인. 기본 디렉터리를 참조하는 방식은 [DATA_PUMP_DIR 설정](#datapump) 확인 |

<a id="access-test-lab"></a>

## 추가 실습 · ACCESS_TEST 장비 수량 조회

앞에서 만든 버킷, 카탈로그 마운트와 자격 증명을 재사용한다. 이 실습은 장비 레코드 5행을 Iceberg에 커밋하고, 스냅샷 전체와 그 안의 Parquet 파일 하나를 각각 Oracle에서 조회한다.

<a id="seed"></a>

### A-1. 샘플데이터 준비

**실행 위치가 `aiagent`로 바뀐다.** Iceberg 데이터는 MinIO에 저장되고 커밋은 Polaris에 등록된다. [2-1](#polaris)과 [4-3](#transport)을 마친 뒤, Polaris 서비스와 같은 사설 DNS를 사용하는 셸을 연다. 아래 HTTPS 관리 호출에는 구축 시 보관한 Polaris 관리자 ID·secret을, S3 쓰기에는 5-1의 writer ID·secret을 입력한다.

```bash
pid=$(systemctl show polaris-native -p MainPID --value)
sudo nsenter -t "$pid" -m -r -- sudo -u polaris -H bash
```

새 셸에서 실행한다.

```bash
cd /var/lib/polaris
python3.11 -m venv ~/.venvs/iceberg-writer
source ~/.venvs/iceberg-writer/bin/activate
python -m pip install --no-index --find-links=/srv/offline/wheels 'pyiceberg[pyarrow]==0.12.0' 'pyarrow==26.0.1' requests
export AWS_CA_BUNDLE=/etc/polaris/certs/ca.crt SSL_CERT_FILE=/etc/polaris/certs/ca.crt
```

아래 명령 전체를 `PY` 줄까지 붙여 넣는다. 일반 객체 업로드와 달리 PyIceberg가 데이터 파일·매니페스트·메타데이터를 기록하고 REST 카탈로그에 커밋한다. 신규 생성은 첫 질문에 Enter를 누른다. 메모리 카탈로그를 복구할 때에는 **마지막으로 성공한 커밋에서 보관한** `s3://…metadata.json`을 입력한다. [PyIceberg 테이블 쓰기 API](https://py.iceberg.apache.org/api/)

```bash
python - <<'PY'
import getpass

import pyarrow as pa
from pyarrow import fs
import requests
from pyiceberg.catalog import load_catalog

# 복구하는 경우에만 보관해 둔 커밋의 메타데이터 주소를 입력한다.
print('기존 커밋 복구용 metadata S3 URI (신규 또는 기존 테이블 조회 시 Enter): ', end='', flush=True)
with open('/dev/tty', encoding='utf-8') as terminal:
    register_uri = terminal.readline().strip()
ca = "/etc/polaris/certs/ca.crt"
base = "https://polaris-443.native-iceberg.test"
storage = "https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com"
# Polaris 관리자 ID와 secret은 aiagent의 /etc/polaris/bootstrap/polaris-auth.env에서 확인한다.
# 입력 순서는 POLARIS_ROOT_CLIENT_ID, POLARIS_ROOT_CLIENT_SECRET이다.
client_id = getpass.getpass("Polaris OAuth client ID: ")
password = getpass.getpass("Polaris OAuth client secret: ")
# MinIO Writer ID와 secret은 ai-platform의 /home/opc/native-iceberg-poc/config/polaris-s3.env에서 확인한다.
# 입력 순서는 POLARIS_S3_ACCESS_KEY, POLARIS_S3_SECRET_KEY이다.
writer_id = getpass.getpass("MinIO writer access key ID: ")
writer_key = getpass.getpass("MinIO writer secret key: ")
# 카탈로그는 OAuth, 객체 쓰기는 별도의 MinIO writer 키로 인증한다.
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
    # MinIO의 iceberg/ 경로를 사용하는 native_catalog를 Polaris에 등록한다.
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
# 테이블을 등록할 NATIVE_POC 네임스페이스가 없으면 생성한다.
catalog.create_namespace_if_not_exists("NATIVE_POC")
name = ("NATIVE_POC", "ACCESS_TEST")
schema = pa.schema([("ID", pa.int64()), ("ITEM_NAME", pa.string()),
                    ("QUANTITY", pa.int64()), ("STATUS", pa.string())])
data = pa.Table.from_arrays([[1,2,3,4,5], ["ENGINE","SENSOR","RADAR","ANTENNA","CONTROL_UNIT"],
                             [100,200,300,400,500], ["PASS","PASS","FAIL","PASS","FAIL"]], schema=schema)
location = "s3://iceberg-native-poc/iceberg/NATIVE_POC/ACCESS_TEST"
if catalog.table_exists(name):
    table = catalog.load_table(name)
elif register_uri:
    if not register_uri.startswith(location + "/metadata/") or not register_uri.endswith(".metadata.json"):
        raise ValueError("Supply the committed metadata URI under this lab table's metadata prefix")
    # 기존 커밋의 메타데이터 URI로 ACCESS_TEST를 카탈로그에 다시 등록한다.
    table = catalog.register_table(name, register_uri)
else:
    s3 = fs.S3FileSystem(access_key=writer_id, secret_key=writer_key, region="us-east-1",
                         scheme="https", endpoint_override="ai-platform.subnet0lab23ai.labswoko.oraclevcn.com", tls_ca_file_path=ca)
    prefix = location.removeprefix("s3://")
    if s3.get_file_info(fs.FileSelector(prefix, allow_not_found=True)):
        raise RuntimeError("Storage already has files. Enter the known committed metadata URI at the recovery prompt.")
    # 지정한 MinIO 경로에 Iceberg v2 테이블 NATIVE_POC.ACCESS_TEST를 생성한다.
    table = catalog.create_table(name, schema=schema, location=location,
                                 properties={"format-version":"2","write.parquet.compression-codec":"snappy"})
if table.location().rstrip("/") != location:
    raise RuntimeError("Existing table uses a different location.")
# 기존 커밋이 있으면 행을 추가하지 않고 5행 실습 데이터와 비교한다.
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
PY
```

`SNAPSHOT`은 현재 스냅샷 ID, `METADATA`는 복구에 쓸 S3 URI, `PARQUET_URI`는 Oracle에서 개별 파일을 조회할 HTTPS URI다. 새로 커밋하면 파일명이 달라질 수 있다. [A-3의 파일 조회](#access-parquet)에서 사용할 `PARQUET_URI`를 복사하고 복구용 `METADATA`도 보관한다. 이어서 DB서버 VM에서 현재 스냅샷을 조회한다.

<a id="snapshot"></a>
<a id="code-03-read-iceberg"></a>

### A-2. 현재 Iceberg 스냅샷과 실제 데이터 조회

DB서버 VM에서 `IBG_POC@ORCLPDB2`로 접속한 뒤 실행한다.

**ACCESS_TEST의 장비 데이터 직접 조회**

```sql
SET LINESIZE 120 PAGESIZE 100 TAB OFF FEEDBACK OFF
COLUMN item_name FORMAT A20
COLUMN status FORMAT A8
SELECT *
FROM NATIVE_POC.ACCESS_TEST@MINIO_NATIVE_ONPREM
ORDER BY id;
```
```text
        ID ITEM_NAME              QUANTITY STATUS
---------- -------------------- ---------- --------
         1 ENGINE                      100 PASS
         2 SENSOR                      200 PASS
         3 RADAR                       300 FAIL
         4 ANTENNA                     400 PASS
         5 CONTROL_UNIT                500 FAIL
```

이어서 Polaris가 반환하는 현재 스냅샷 ID와 메타데이터 URI를 확인합니다.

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

### A-3. MinIO 객체를 외부 테이블과 Oracle 뷰로 연결

<a id="object-json"></a>
<a id="access-parquet"></a>

#### ACCESS_TEST가 만든 Parquet 객체 읽기

[A-1 샘플데이터 준비](#seed)에서 출력한 `PARQUET_URI` 중 하나를 사용한다. 아래 주소는 검증 VM의 실제 파일이다. 새로 커밋했다면 `DEFINE` 줄의 주소를 자신의 출력값으로 바꾼다. `IBG_POC@ORCLPDB2`에서 같은 주소로 파일을 읽고 외부 테이블을 만든다.

```sql
SET DEFINE ON
SET VERIFY OFF
COLUMN file_header FORMAT A11
DEFINE access_parquet_uri = 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet'

SELECT DBMS_LOB.GETLENGTH(payload) AS file_bytes,
       UTL_RAW.CAST_TO_VARCHAR2(DBMS_LOB.SUBSTR(payload, 4, 1)) AS file_header
FROM (SELECT DBMS_CLOUD.GET_OBJECT(
               credential_name => 'NATIVE_MINIO_CRED',
               object_uri      => '&access_parquet_uri') AS payload
      FROM dual);
```
```text
FILE_BYTES FILE_HEADER
---------- -----------
      1711 PAR1
```

#### 실습용 외부 테이블과 뷰 확인

`IBG_POC`의 기존 객체를 확인합니다.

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

저장한 주소로 `DBMS_CLOUD.GET_OBJECT`를 호출하여 MinIO에서 객체 본문을 읽습니다. 검증 데이터에서는 `METADATA_BYTES = 1757`과 A-2에서 확인한 스냅샷 ID가 나옵니다.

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

같은 SQL*Plus 세션에서 앞서 읽은 파일의 `access_parquet_uri`를 그대로 사용한다. 이 외부 테이블은 그 파일 한 개의 데이터 행을 읽는다.

```sql
CREATE TABLE XT_ACCESS_FILE (
  id NUMBER(20), item_name VARCHAR2(4000 BYTE), quantity NUMBER(20), status VARCHAR2(4000 BYTE)
) ORGANIZATION EXTERNAL (
  TYPE ORACLE_BIGDATA DEFAULT DIRECTORY ICEBERG_LAB_LOG
  ACCESS PARAMETERS (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
  )
  LOCATION ('&access_parquet_uri')
);
```

```sql
CREATE VIEW V_ACCESS_FILE AS SELECT id, item_name, quantity, status FROM XT_ACCESS_FILE;
UNDEFINE access_parquet_uri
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

### A-4. 장비 수량과 상태별 집계

`IBG_POC@ORCLPDB2`에서 다음 SELECT로 상세 행과 두 뷰의 집계를 확인한다.

**기존 뷰 조회.** `V_ACCESS_TEST`와 `V_ACCESS_FILE`이 있는 검증 VM에서는 다음 두 문장을 실행합니다.

```sql
SELECT id, item_name, quantity, status FROM v_access_test ORDER BY id;
SELECT COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_file;
```

첫 쿼리는 Iceberg 스냅샷의 5행을, 두 번째 쿼리는 MinIO의 Parquet 파일에서 `ROW_COUNT = 5`, `TOTAL_QUANTITY = 1500`을 반환합니다. 상태별 수량은 [아래 집계 SQL](#code-06-query-views)에서 확인할 수 있습니다.

<a id="code-06-query-views"></a>

#### 상세 행과 상태별·뷰별 집계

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

### A-5. DBMS_CLOUD로 같은 Parquet 파일 연결 (선택)

새 창고에서는 `file_uri_list`를 [A-1](#seed)의 `PARQUET_URI`로 바꾼다. 이제 `SQL>`에서 다시 `IBG_POC`로 접속한다. `XT_CLOUD_FILE`은 이 선택 예제에서 한 번 생성하는 테이블이다.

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

<a id="operations"></a>

## 8. 서비스 시작·중지·재시작

검증 VM의 실제 유닛명과 계정으로 진행한다. 이 환경의 `native-polaris-catalog-restore`는 기존 고정 5행 테이블을 복구한다. 새로 설치한 환경에는 복구 유닛이 없으므로 [A-1](#seed)의 복구 입력에 보관한 커밋의 `METADATA`를 제공한다. 재시작으로 Oracle 전용 reader가 사라졌으면 [6-2](#polaris-client-secret)의 principal·역할과 키를 재발급하고, 해당 키를 사용하는 Oracle 자격 증명도 갱신한 뒤 조회한다.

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

기존 검증 VM에서 Polaris를 시작하면 복구 유닛도 기동되고, 중지하면 복구 유닛도 중지된다.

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

기존 복구 유닛의 대상은 **`ACCESS_TEST`**다. 메모리 카탈로그 재시작 후 `FILE_INVENTORY`는 MinIO를 먼저 기동한 뒤 [등록 배치](#inventory-commit)를 같은 디렉터리에서 다시 실행한다. 배치는 `iceberg/file-inventory-control/committed-metadata.txt`에 보관한 마지막 커밋을 등록하고, 같은 원천 키는 건너뛴다. 이후 [Oracle 조회](#inventory-query)로 확인한다. 테이블을 갱신하는 환경에서는 재시작 전에 현재 커밋을 보존하도록 영속 카탈로그 또는 복구 절차를 갖춘다.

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
