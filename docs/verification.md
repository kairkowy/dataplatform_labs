# 실제 배치의 검증 결과와 장애 분석 기록

현재 3대 서비스 VM 배치에서 확인한 결과를 먼저 제시한다. 이전 배치의 DNS·주소와 SQL은 해당 시점의 비교 기록이다. 새 환경은 [README 구축 순서](../README.md#prepare)를 따른다.

<a id="current"></a>

## 최종 배치 · 2026-12-10

Polaris VM(Oracle Linux 8.10 x86_64)에서 Temurin 21.0.13.1과 Apache Polaris 1.6.0을 실행했다. DNS와 Polaris는 같은 기본 사설 IP의 53과 443을 각각 사용한다. Object storage VM은 기본 사설 IP의 443에서 MinIO를 실행한다. 이전 Polaris·보조 주소 유닛의 자동 시작을 해제하고 이전 리스너를 내린 뒤 DB 조회를 반복했다.

| 실제 확인 항목 | 결과 |
| --- | --- |
| TLS와 OAuth | DB서버 VM에서 기존 CA로 새 서버의 인증서 이름을 확인했다. Polaris VM에서 인증된 카탈로그·네임스페이스·테이블 조회 모두 200 |
| 사설 DNS와 두 마운트 | DB서버 VM에서 Polaris 이름은 Polaris VM의 사설 IP로, 두 S3 버킷 이름은 Object storage VM의 사설 IP로 해석됐다. 두 마운트의 스냅샷은 모두 `6552623031202295028` |
| 요청 경로 | 동일 SQL 실행 구간에 DB서버 VM에서 Polaris VM으로 향하는 TCP 53 질의와 443 연결이 관측됐다. MinIO는 Polaris VM의 내부 이름 사용 metadata GET 206과 DB의 S3 버킷 이름 사용 Parquet GET 200을 기록했다. |
| 실제 사용자 SQL | ORCLPDB2에서 IBG_POC 비밀번호로 직접 로그인. 생성 SQL 815자. 5행, 수량 합계 1500, PASS 3건, FAIL 2건 |
| 뷰·파일 | 두 뷰 각각 5행·1500. DBMS_CLOUD 서명 읽기로 metadata JSON 1757, manifest list 1794, manifest 4458, Parquet 1711바이트 |

DB서버 VM에서 실제 `IBG_POC@ORCLPDB2` 로그인으로 현재 `MINIO_NATIVE_ONPREM`의 조회 스크립트를 재실행해 5행·합계 1500·PASS 3·FAIL 2를 확인했다. OAuth Bearer와 S3 SigV4에 쓰인 두 Credential 이름은 [검증 환경의 인증 명세](../README.md#authentication)에 있다.

이 결과를 재현하는 단계는 [사설 DNS 경로](../README.md#dns), [카탈로그·파일 조회](../README.md#queries), [합격 기준](../README.md#result)에 있다.

<a id="history"></a>

## 이전 배치의 검증 및 장애 분석

이 아래의 `lake.test`, `10.20.0.*` 및 실습용 마운트 이름은 이전 분석을 설명하는 예시다. 현재 VM에서 실행할 값과 스크립트는 [실측 프로필](../README.md#live-sql)을 사용한다.

### 2026-12-10 14:21 KST · 전용 DNS 이전 후 검증

DB, 전용 DNS VM, Polaris·MinIO 서버의 3대 배치에서 검증했다. DB와 플랫폼의 NetworkManager 프로필 및 Polaris 서비스 리졸버를 새 DNS로 전환했다. 새 VM에서 DB와 플랫폼이 보낸 TCP 53 질의를 관측했다. 미등록 이름은 NXDOMAIN이었다. 기존 플랫폼 DNS 유닛, 부팅 링크, 실행 파일, 설정을 제거한 뒤 예전 호스트의 53번 리스너가 0개인지 확인했다.

전환 중 네트워크 설정을 재적용하면서 수동 등록된 Polaris 보조 IP가 사라졌다. 같은 주소를 활성 프로필에도 저장한 뒤 두 번 재적용해 기본 IP와 보조 IP가 모두 유지됨을 확인했다. Polaris JVM과 MinIO의 프로세스 ID는 유지됐고 OAuth 인증 후 카탈로그·네임스페이스·테이블은 각각 200을 반환했다.

| 구 DNS 제거 후 실제 검사 | 결과 |
| --- | --- |
| Oracle 직접 로그인, 두 카탈로그 마운트 | `IBG_POC`, `ORCLPDB2`, 프록시 없음. 두 마운트 모두 스냅샷 `6552623031202295028` |
| 생성 SQL과 뷰 | Native SQL 815자, 5행·합계 1500·PASS 3·FAIL 2. `V_ACCESS_TEST`, `V_ACCESS_FILE`도 각각 5행·1500 |
| 새 DNS·HTTPS 경로 | DB발 Polaris 및 글로벌·리전 버킷 이름 조회, 플랫폼발 내부 MinIO 이름 조회, DB발 두 HTTPS 주소의 TCP 연결 확인 |
| 서명 객체 읽기 | JSON 1757, manifest list 1794, manifest 4458, Parquet 1711바이트. DB발 GET 네 건 모두 MinIO 200 |

**2026-12-10 외부 테이블·뷰 추가 검증.** ORCLPDB2의 `IBG_POC`에 `XT_ACCESS_ICEBERG`, `XT_ACCESS_FILE`, `V_ACCESS_TEST`, `V_ACCESS_FILE`을 상시 설치했다. 전용 디렉터리 `ICEBERG_LAB_LOG`에 이 사용자용 READ·WRITE를 부여했다. 새 비밀번호 로그인 세션에서 두 뷰 모두 5행·수량 합계 1500을 반환했다. Iceberg 뷰의 상태별 집계는 PASS 3건·700, FAIL 2건·800이었다. 네 객체 모두 VALID였다.

설치 도중 `DBMS_CLOUD.GET_OBJECT`는 메타데이터 1757바이트를 읽었고, `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`은 `logdir`를 지정해도 기본 `DATA_PUMP_DIR` 확인에서 `ORA-06564`를 반환했다. [검증된 SQL](../sql/04-objects-and-views.sql)은 전용 디렉터리를 명시한 `ORACLE_BIGDATA` DDL을 사용한다.

Oracle DB가 외부 인터넷, 공용 AWS S3, OCI DNS에 접근할 수 없는 환경을 위한 PoC 기록이다. Oracle은 Polaris에서 현재 테이블과 스냅샷을 찾고, S3 형식의 호스트명으로 MinIO의 파일을 읽는다. 아래 IP, 호스트명 및 버킷 이름은 배포 예시다.

**Polaris와 MinIO를 같은 VM에서 운영하던 시점의 검증.** Oracle의 `IBG_POC` 비밀번호 직접 로그인으로 Object storage VM의 기존 `polaris-native.service`와 `minio-native.service`를 조회했다. `MINIO_NATIVE_ONPREM`에서 SQL을 생성·실행해 **5행, 수량 합계 1500, PASS 3건, FAIL 2건**을 확인했다. DB의 버킷·Polaris 이름 세 개는 사설 DNS가 해석했고 두 서비스 모두 HTTPS 443을 사용했다.

### 어디에서 막혔나

| 관측한 현상 | 해결과 확인 근거 |
| --- | --- |
| PDB의 ACL이 있는데도 서명 읽기에서 `ORA-20401`, 내부 오류 `ORA-24247` 발생 | 이 CDB에서는 `C##CLOUD$SERVICE`에 적용되는 루트 호스트 ACE가 필요했다. 사설 Polaris 한 곳의 루트 443 `HTTP` ACE를 부여하자 REST 200, 회수하자 다시 실패했다. Polaris와 버킷의 글로벌·리전 이름 세 곳에 적용한 뒤 서명 읽기가 성공했다. |
| 서명 읽기가 성공한 뒤에도 SQL 생성에서 `ORA-06564` 발생 | `IBG_POC` 소유 Scheduler 작업의 실제 `SESSION_USER`가 `SYS`였다. 같은 MinIO Credential을 사용해 `IBG_POC`로 직접 로그인하자 SQL 생성과 실행이 성공했다. |
| DB가 S3 형식의 이름으로 폐쇄망 MinIO에 접속해야 함 | DB의 기본 리졸버를 사설 DNS로 지정했다. 버킷의 두 이름은 MinIO 주소로, Polaris 이름은 카탈로그 주소로 응답한다. DB발 TCP 53 질의와 두 사설 주소의 TCP 443 연결, MinIO가 수신한 원래 S3 호스트명을 대조했다. |
| 기존 플랫폼에서 MinIO와 Polaris가 모두 HTTPS 기본 포트를 사용해야 함 | 기존 VNIC의 기본 주소에 MinIO를 유지하고 보조 사설 IPv4에 기존 Polaris JVM을 바인딩했다. DB에서 TLS 서버 이름을 확인하고, 포트를 생략한 HTTPS URI로 마운트했다. 앞선 비교에서는 명시적 `:443` 마운트가 SQL 생성 중 `ORA-20006`을 반환했다. |

### 요청 경로와 인증

```mermaid
flowchart LR
    DB["Oracle 26ai · PoC PDB"]
    DNS["폐쇄망 사설 DNS"]
    CAT["Apache Polaris · 사설 주소"]
    OBJ["MinIO · 가상 호스트형 S3"]
    DB -->|"버킷 및 카탈로그 이름 조회 · TCP 53"| DNS
    DB -->|"OAuth 2.0 Bearer · HTTPS 443"| CAT
    DB -->|"버킷 호스트명 유지 · SigV4 · HTTPS 443"| OBJ
    CAT -->|"endpointInternal · HTTPS 443"| OBJ
```

| 연결 | 용도 | 확인할 값 |
| --- | --- | --- |
| DB → 사설 DNS | 버킷 및 Polaris FQDN의 A 레코드 조회 | 이번 시험은 TCP 53과 `options use-vc` 사용. 일반 UDP 리졸버를 배포할 경우 UDP 53도 별도 검증 |
| DB → Polaris | OAuth 토큰 발급·갱신, 네임스페이스 및 LoadTable 조회 | 사설 카탈로그 FQDN, HTTPS 443, Oracle Wallet의 신뢰 CA |
| DB → MinIO | 버킷 리전 확인과 Iceberg 객체 읽기 | 두 버킷 FQDN, HTTPS 443, SigV4 리전 `us-east-1` |
| Polaris → MinIO | 카탈로그 내부의 S3 접근 | `endpointInternal`의 내부 FQDN, HTTPS 443, Polaris Java 신뢰 저장소와 스토리지 권한 |

예를 들어 Oracle이 만든 주소가 `https://iceberg-lab.s3.us-east-1.amazonaws.com/iceberg/SALES/ORDERS/metadata/00001.metadata.json`이면, DNS는 호스트명에 대해 MinIO의 사설 IP만 응답한다. URL의 호스트명과 객체 경로는 유지된다. 이 호스트명은 TLS 이름 검증, S3 가상 호스트 버킷 선택, SigV4 서명 검증에 모두 쓰인다.

### 사설 DNS와 서비스 이름

예시에서 DNS와 MinIO는 플랫폼 서버의 기본 주소 `10.20.0.20`, Polaris HTTPS는 같은 인터페이스의 보조 주소 `10.20.0.30`이다. DB에서 플랫폼까지 TCP 53과 두 대상 주소의 TCP 443을 검증했다.

```ini
# dnsmasq.conf
port=53
listen-address=10.20.0.20
bind-interfaces
no-resolv
no-hosts
host-record=iceberg-lab.s3.amazonaws.com,10.20.0.20
host-record=iceberg-lab.s3.us-east-1.amazonaws.com,10.20.0.20
host-record=minio.lake.test,10.20.0.20
host-record=polaris.lake.test,10.20.0.30
```

두 S3 레코드는 시험 버킷 하나에 대응한다. `minio.lake.test`는 Polaris의 `endpointInternal`에 지정하는 MinIO 내부 이름이다. 기존 `native-iceberg-dns.service`의 dnsmasq에 이 이름을 포함한 네 레코드를 등록했다. `no-resolv`와 `no-hosts`를 사용하며 외부 포워더를 두지 않았다.

폐쇄망 시험 프로세스에서 사용한 리졸버 형식은 다음과 같다.

```conf
# /etc/resolv.conf, 예시
nameserver 10.20.0.20
options use-vc timeout:2 attempts:1
```

DB서버 VM의 최종 직접 로그인 시험에서는 시스템 리졸버를 사설 DNS로 전환하고 시스템 `/etc/hosts`에서도 PoC 세 줄을 제외했다. 성공 후 DB의 활성 NetworkManager 프로필에 사설 DNS와 `use-vc`를 저장하고 DHCP의 IPv4·IPv6 DNS 수신을 껐다. 실습 VM 이미지는 NetworkManager의 DNS 관리가 기본적으로 꺼져 있어 `dns=default`, `rc-manager=file`로 설정하고 OCI 호스트 정보 보존값 `PRESERVE_HOSTINFO=2`를 적용했다. 이 값은 해당 이미지에만 해당한다. DB서버 VM의 재부팅 없이 프로필을 다시 읽어 적용 상태를 검증했다.

### MinIO와 Polaris

시험 DB는 Oracle AI Database 26ai Enterprise Edition 23.26.4.0.0(RU 40007731), 카탈로그는 Apache Polaris 1.6.0이다. 테스트 테이블은 파티션이 없는 Iceberg v2 / Parquet다. 완전 폐쇄망에 배포할 때는 DNS·MinIO 바이너리, Polaris 서버 배포본, JDK와 신뢰할 CA 인증서를 사전에 반입한다. DB·Polaris·MinIO의 시계는 같은 내부 시간원을 사용하도록 구성한다.

**기존 systemd 서비스 적용.** `native-polaris-address.service`가 서버에 할당된 보조 IPv4를 기존 NIC에 올린다. `polaris-native.service`는 `/etc/polaris/native443.env`에서 `QUARKUS_HTTP_HOST`와 `QUARKUS_HTTP_SSL_PORT=443`을 읽는다. 카탈로그 DNS 이름을 SAN에 담은 인증서와 개인 키 경로를 같은 파일에 지정한다. 서비스는 `CAP_NET_BIND_SERVICE`로 443을 열고, `/etc/polaris/private-resolv.conf`를 서비스의 `/etc/resolv.conf`에 읽기 전용으로 마운트한다. DB와 Polaris는 같은 사설 DNS를 사용한다.

**시험 카탈로그 복구.** 기존 Polaris의 메타스토어는 `in-memory`다. `native-polaris-catalog-restore.service`가 OAuth로 접속해 카탈로그, 네임스페이스, 테이블을 조회하고 누락된 항목만 등록한다. 이 고정 데이터셋에서는 이미 존재하는 Iceberg 메타데이터 JSON을 가리킨다. 실제 JVM 재기동 후 세 항목이 복구되고 같은 스냅샷이 반환됐다. 관련 서비스의 자동 시작과 실행 상태를 확인했다. VM 전체 재부팅과 임의의 다른 테이블 복구는 검증 범위 밖이다.

MinIO의 가상 호스트 도메인과 서명 리전을 일치시킨다.

```ini
MINIO_DOMAIN=s3.amazonaws.com,s3.us-east-1.amazonaws.com
MINIO_SITE_REGION=us-east-1
```

- MinIO 인증서 SAN에 글로벌·리전 버킷 호스트명과 Polaris가 사용하는 내부 서비스 이름을 넣는다. Oracle Wallet은 MinIO·Polaris의 발급 CA를, Polaris의 Java 신뢰 저장소는 MinIO 발급 CA를 신뢰해야 한다.
- Oracle 읽기 계정에는 대상 버킷의 `s3:GetBucketLocation`, `s3:ListBucket`과 해당 객체의 `s3:GetObject`를 부여한다. 실제 서버의 읽기 정책에서 이 범위를 확인했다. Polaris 쓰기 계정은 별도로 관리한다.
- Polaris REST 인증용 Bearer Credential과 MinIO S3 읽기 Credential을 구분한다. 사전 서명 URL은 지정된 S3 작업에 대한 한시적인 서명이므로 로그·이슈·커밋에 담지 않는다.

Polaris 카탈로그의 스토리지 설정 예시다. `endpointInternal`은 Polaris가 소비한다. 이 PoC는 클라이언트용 `endpoint`를 생략해 Oracle의 버킷 가상 호스트 URI를 유지한다.

```json
{
  "storageConfigInfo": {
    "storageType": "S3",
    "allowedLocations": ["s3://iceberg-lab/iceberg"],
    "endpointInternal": "https://minio.lake.test",
    "pathStyleAccess": true,
    "region": "us-east-1"
  }
}
```

### 검증 순서

#### 1. DB에서 DNS 응답과 TLS 이름 검증

```bash
DNS_IP=10.20.0.20
BUCKET=iceberg-lab
for HOST in "$BUCKET.s3.amazonaws.com" "$BUCKET.s3.us-east-1.amazonaws.com"; do
  dig @"$DNS_IP" +tcp +noall +answer "$HOST" A
  getent ahostsv4 "$HOST"
  openssl s_client -connect "$HOST:443" -servername "$HOST" \
    -verify_hostname "$HOST" -verify_return_error \
    -CAfile /path/to/lab-ca.pem </dev/null
done
```

`dig @서버`는 대상 DNS의 응답을, `getent`는 OS의 이름 조회 결과를 검사한다. 실제 Oracle 경로는 별도로 DB 요청 시각, DNS 서버의 A 응답, MinIO 로그의 클라이언트·호스트명·객체 경로·응답 코드를 맞춰 확인한다. MinIO 읽기 키를 사용하기 전에 두 버킷 이름이 사설 IP로만 해석되는지 검증한다.

#### 2. Oracle PDB의 ACL과 Wallet 확인

아래 SQL은 DBA가 **시험 대상 PDB**에서 실행한다. 예시 이름을 실제 값으로 바꾼다.

```sql
SELECT SYS_CONTEXT('USERENV', 'CON_NAME') AS pdb FROM dual;

SELECT host, lower_port, upper_port, principal, privilege, grant_type, private_target
FROM dba_host_aces
WHERE host IN ('iceberg-lab.s3.amazonaws.com',
               'iceberg-lab.s3.us-east-1.amazonaws.com',
               'polaris.lake.test')
ORDER BY host, lower_port, principal, privilege;

SELECT property_name, property_value
FROM database_properties
WHERE property_name = 'SSL_WALLET';

SELECT wallet_path, principal, privilege
FROM dba_wallet_aces
WHERE principal IN ('IBG_POC', 'C##CLOUD$SERVICE');
```

Oracle의 S3 호환 엔드포인트 예시에는 `s3://bucket.myprivatesite.com/file`과 `private_target => TRUE`가 나온다. 여기서 `s3://`는 `DBMS_CLOUD`가 S3 인증을 선택하는 표기이고 전송은 HTTPS 443이다. Iceberg 메타데이터의 `s3://bucket/key`는 테이블 파일 위치 표기다. 엔드포인트 예시를 그대로 적용하기 전에 실제 DB가 생성한 URI와 PDB의 ACL을 비교한다. [Oracle 26ai DBMS_CLOUD URI 형식](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_cloud.html)

**이 PoC의 멀티테넌트 구성에서 확인한 차이** — PDB에 서비스 소유자의 `HTTP` ACE가 있어도 `DBMS_CLOUD`가 `ORA-24247`로 실패했다. `CDB$ROOT`에 사설 Polaris FQDN의 443 `HTTP` ACE를 부여하자 포트를 생략한 URI에서 REST 200과 테이블 1건을 확인했다. 루트에서 회수하자 실시간 REST 호출은 다시 실패했다. 이후 루트에 **Polaris FQDN, 버킷 글로벌 FQDN, 버킷 리전 FQDN**의 443 ACE를 함께 적용했을 때 Oracle의 `GET_OBJECT`가 실제 스냅샷 메타데이터를 읽었다. 비교 시험에서는 세 권한을 회수했고, 성공 확인 후 같은 범위를 만료 없는 ACE로 적용했다. [Oracle DBMS_CLOUD 설치 시 ACE 구성](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/configure-dateabase-aces-for-dbms_cloud.html)

루트의 `PRIVATE_TARGET`과 OS의 실제 DNS 목적지는 별도로 확인한다. 이 환경의 루트에서는 `private_target=>TRUE`로 신규 ACE를 추가하면 `ORA-24266`이 발생했다. 기존 루트의 해석 유형을 유지하고 DB의 리졸버를 사설 DNS로 제한해 실제 사설 IP를 검증했다. Oracle ACL의 권한 이름 `HTTP`는 여기서 HTTPS 443 연결에 사용한다. [Oracle ORA-24266](https://docs.oracle.com/en/error-help/db/ora-24266/)

다음은 **DBA의 루트 세션용** 예시다. `:fqdn`에 위 세 FQDN을 한 곳씩 바인딩한다. 기존 권한을 먼저 조회하고, 다음 블록은 시험용 ACE가 없을 때만 실행한다. `:expires_at`에는 같은 시험에서 부여와 회수에 사용할 짧은 만료 시각을 시간대 포함 문자열로 전달한다.

```sql
SELECT SYS_CONTEXT('USERENV','CON_NAME') AS container_name FROM dual;
SELECT host, lower_port, upper_port, principal, privilege, end_date
FROM dba_host_aces
WHERE host = :fqdn AND principal = 'C##CLOUD$SERVICE';

BEGIN
  IF SYS_CONTEXT('USERENV','CON_NAME') <> 'CDB$ROOT' THEN
    RAISE_APPLICATION_ERROR(-20000, 'Run in CDB$ROOT');
  END IF;
  DBMS_NETWORK_ACL_ADMIN.APPEND_HOST_ACE(
    host => :fqdn, lower_port => 443, upper_port => 443,
    ace => XS$ACE_TYPE(privilege_list => XS$NAME_LIST('http'),
      principal_name => 'C##CLOUD$SERVICE', principal_type => XS_ACL.PTYPE_DB,
      end_date => TO_TIMESTAMP_TZ(:expires_at,'YYYY-MM-DD HH24:MI:SS TZH:TZM')));
  COMMIT;
END;
/
```

DB 시험을 마친 후 같은 루트 세션에서 **이번 시험에서 추가한 ACE에만** 동일한 FQDN·만료 시각으로 회수를 실행한다. 앞의 사전 조회와 비교해 원래 권한으로 복구됐는지 확인한다.

```sql
BEGIN
  IF SYS_CONTEXT('USERENV','CON_NAME') <> 'CDB$ROOT' THEN
    RAISE_APPLICATION_ERROR(-20000, 'Run in CDB$ROOT');
  END IF;
  DBMS_NETWORK_ACL_ADMIN.REMOVE_HOST_ACE(
    host => :fqdn, lower_port => 443, upper_port => 443,
    ace => XS$ACE_TYPE(privilege_list => XS$NAME_LIST('http'),
      principal_name => 'C##CLOUD$SERVICE', principal_type => XS_ACL.PTYPE_DB,
      end_date => TO_TIMESTAMP_TZ(:expires_at,'YYYY-MM-DD HH24:MI:SS TZH:TZM')),
    remove_empty_acl => TRUE);
  COMMIT;
END;
/
```

`IBG_POC`에서 직접 호출한 `UTL_HTTP`와 `DBMS_CLOUD` 패키지 소유자의 직접 호출을 같은 고정 HTTPS URI로 비교하면 스키마에 따른 접근 차이를 볼 수 있다. PoC에서는 서비스 소유자용 진단 프로시저를 승인 후 고유 이름으로 생성해 한 번 실행하고 삭제했다. [Oracle DBMS_CLOUD 구성 검증 절차](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/verify-configuration-dbms_cloud.html)

#### 3. 카탈로그와 메타데이터 확인

기존 Polaris 카탈로그, Iceberg 테이블, 유효한 OAuth Credential 및 MinIO 읽기 Credential을 준비한다. 예시는 신규 마운트를 생성하므로 이미 존재하는 마운트는 조회 단계부터 사용한다.

신규 Credential이 필요하면 마운트할 PDB의 PoC 스키마에서 다음 형식으로 생성한다. 바인드 값은 배포 환경의 비밀 저장소 또는 보안 입력으로 전달한다. `polaris_scope`에는 그 카탈로그를 읽을 수 있는 역할의 scope를 사용한다.

```sql
BEGIN
  DBMS_SHARE.CREATE_BEARER_TOKEN_CREDENTIAL(
    credential_name => 'POLARIS_OAUTH_CRED',
    token_endpoint  => 'https://polaris.lake.test/api/catalog/v1/oauth/tokens',
    client_id       => :polaris_client_id,
    client_secret   => :polaris_client_secret,
    token_scope     => :polaris_scope,
    grant_type      => 'client_credentials');

  DBMS_CLOUD.CREATE_CREDENTIAL(
    credential_name => 'MINIO_READ_CRED',
    username => :minio_access_key,
    password => :minio_secret_key);
END;
/
```

```sql
BEGIN
  DBMS_CATALOG.MOUNT_ICEBERG(
    catalog_name            => 'ICEBERG_LAB',
    endpoint                => 'https://polaris.lake.test/api/catalog/v1/native_catalog',
    catalog_credential      => 'POLARIS_OAUTH_CRED',
    data_storage_credential => 'MINIO_READ_CRED',
    configuration           => SYS.JSON_OBJECT_T(
      '{"bucketRegion":"us-east-1","namespaceSeparator":"%1F"}'),
    enabled                 => TRUE,
    catalog_type            => 'ICEBERG_POLARIS');
END;
/

SELECT owner, table_name
FROM TABLE(DBMS_CATALOG.GET_TABLES('ICEBERG_LAB'));

SELECT JSON_VALUE(metadata, '$.tableDetails.metadataLocationURL') AS metadata_url
FROM TABLE(DBMS_CATALOG.GET_TABLES(
  catalog_name => 'ICEBERG_LAB', schema_name => 'NATIVE_POC',
  table_name => 'ACCESS_TEST', column_flags => 8));
```

실제 비교에서는 URL에 `:443`을 명시한 마운트가 메타데이터 조회에 성공했으나 SQL 생성에서 `ORA-20006`이 발생했다. 포트를 생략한 마운트는 루트 ACE를 구성한 뒤 메타데이터 조회에 성공해 최종 시험에 사용했다. [Oracle DBMS_CATALOG](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_catalog.html)

#### 4. 저장소 읽기와 최종 SQL 판정

```sql
-- GET_TABLES가 반환한 실제 HTTPS metadata_url을 바인딩한다.
SELECT DBMS_LOB.GETLENGTH(
         DBMS_CLOUD.GET_OBJECT(
           credential_name => 'MINIO_READ_CRED', object_uri => :metadata_url)
       ) AS metadata_bytes
FROM dual;

-- SQL*Plus / SQLcl. 생성된 SELECT 본문을 먼저 확인한다.
SET LONG 100000
SELECT DBMS_CATALOG.GENERATE_TABLE_SELECT(
         catalog_name => 'ICEBERG_LAB', schema_name => 'NATIVE_POC',
         table_name => 'ACCESS_TEST') AS generated_sql
FROM dual;
```

생성된 SELECT를 실행해 전체 행을 확인한다. 같은 SELECT를 인라인 뷰로 감싸 `COUNT(*)`, `SUM(QUANTITY)` 및 `STATUS`별 건수를 확인한다. 이 PoC의 기대값은 **5행, 수량 합계 1500, PASS 3건, FAIL 2건**이다.

```sql
-- SQL*Plus / SQLcl. 이 블록은 위 GENERATE_TABLE_SELECT가 성공한 뒤 사용한다.
SET SERVEROUTPUT ON
DECLARE
  stmt CLOB;
  rows_out SYS_REFCURSOR;
  n NUMBER;
  qty NUMBER;
  passed NUMBER;
  failed NUMBER;
BEGIN
  stmt := REGEXP_REPLACE(
    DBMS_CATALOG.GENERATE_TABLE_SELECT('ICEBERG_LAB','NATIVE_POC','ACCESS_TEST'),
    ';[[:space:]]*$', '');
  OPEN rows_out FOR 'SELECT id, item_name, quantity, status FROM (' ||
                    stmt || ') ORDER BY id';
  DBMS_SQL.RETURN_RESULT(rows_out);
  EXECUTE IMMEDIATE
    'SELECT COUNT(*), SUM(quantity), COUNT(CASE WHEN status=''PASS'' THEN 1 END),
     COUNT(CASE WHEN status=''FAIL'' THEN 1 END) FROM (' || stmt || ')'
    INTO n, qty, passed, failed;
  DBMS_OUTPUT.PUT_LINE('rows='||n||' quantity='||qty||' PASS='||passed||' FAIL='||failed);
END;
/
```

### 기존 플랫폼의 최종 시험

2026-12-10 13:26 KST, `ORCLPDB2`에서 `SESSION_USER=CURRENT_USER=IBG_POC`, `PROXY_USER IS NULL`, 인증 방식 `PASSWORD`를 확인했다. 기존 플랫폼의 OAuth 정보로 갱신형 Credential을 구성하고 `MINIO_NATIVE_ONPREM`을 마운트했다. 기존 `MINIO_POLARIS_443` 마운트에도 이 Credential을 연결했고 두 마운트 모두 스냅샷 `6552623031202295028`을 반환했다.

| 확인 항목 | 실제 결과 |
| --- | --- |
| 테이블 및 SQL 생성 | `NATIVE_POC.ACCESS_TEST` 조회, 리전 버킷의 메타데이터 URL 확인, `ORACLE_BIGDATA` 포함 SQL 815자 생성 |
| 생성 SQL 실행 | 아래 5행, 수량 합계 1500, PASS 3건, FAIL 2건 |
| 생성 SQL 실행 중 MinIO 관측 | DB 사설 IP에서 글로벌 버킷 이름으로 목록 조회, 리전 버킷 이름으로 JSON과 Parquet GET 200. Polaris는 내부 호스트명으로 메타데이터를 읽음 |
| 같은 직접 로그인에서 Oracle 서명으로 네 파일 개별 읽기 | JSON 1757, manifest list 1794, manifest 4458, Parquet 1711바이트. MinIO가 DB발 네 요청에 각각 200을 반환함 |
| 반복 측정 | 준비 실행 1회 후 5회 중앙값. `GET_TABLES` 57.4ms, SQL 생성 121.2ms, 생성 SQL 집계 166.2ms. 이 작은 스냅샷에서 측정한 각 호출의 전체 시간이며 서버 배치에 따른 추가 지연은 별도 측정이 필요함 |
| OAuth 갱신 | 신규 Bearer Credential과 동반 갱신 Credential이 모두 활성. 스키마 갱신 작업 실행 성공을 확인했다. 이 Credential의 만료 주기를 경과한 재발급은 별도 검증 대상이다. |

### 장애 분석 중 비교 시험

| 2026-12-10 관측 | 결과 |
| --- | --- |
| 격리한 Oracle 프로세스에서 Polaris OAuth 갱신 및 명시적 443 마운트의 LoadTable | 성공. 리전 버킷 호스트명과 현재 스냅샷 확인 |
| 두 버킷 이름에서 SigV4 사전 서명 `HeadBucket`, `GetBucketLocation` | 4건 모두 200. 두 이름의 버킷 리전은 `us-east-1` |
| 사전 서명 GET으로 Oracle이 읽은 JSON / manifest list / manifest / Parquet | 각각 1757 / 1794 / 4458 / 1711바이트. 네 파일 모두 상태 200, 원본 SHA-256 일치 |
| 같은 URI에 대한 비서명 `UTL_HTTP` | `IBG_POC`는 MinIO 403 및 요청 ID 수신. `C##CLOUD$SERVICE`는 `BEGIN_REQUEST`에서 `ORA-24247`. 서버에서 첫 요청만 관측 |
| `DBMS_CLOUD.GET_OBJECT`의 Oracle 서명 읽기 | 초기에는 `ORA-20401` / 상세 `ORA-24247`. 루트 세 호스트의 443 ACE를 적용한 뒤 리전 가상 호스트 URI로 메타데이터 1757바이트, 스냅샷 `6552623031202295028`, MinIO 200 확인 |
| 서비스 소유자에 리전 호스트 TCP 443 `CONNECT` 임시 부여 | 부여 전·중·회수 후 동일 실패. 기존 ACE 복구 확인 |
| 동일한 리전 호스트 443 ACL의 `private_target` 전환 | `NO → YES → NO` 세 상태에서 동일 실패. ACL ID와 기존 ACE 3건이 같은지 확인 |
| 서비스 소유자에 리전 버킷 호스트 이름 하나의 `RESOLVE` 임시 부여 | 부여 전·중·회수 후 동일 실패. 기존 이름 해석 ACL로 복구 |
| Native SQL 생성 | 비밀번호 직접 로그인, `SESSION_USER=CURRENT_USER=IBG_POC`, `PROXY_USER IS NULL`. 포트를 생략한 마운트에서 `ORACLE_BIGDATA`를 포함한 SQL 811자 생성 |
| 생성 SQL 실행 및 집계 | 5행, `SUM(QUANTITY)=1500`, `PASS=3`, `FAIL=2`. 직접 로그인 실행 구간에 MinIO에서 글로벌 이름의 버킷 목록 조회와 리전 이름의 메타데이터·Parquet GET을 관측 |
| 파일 읽기 증거 범위 | 앞선 Native SQL 실행에서 리전 호스트의 manifest list 및 manifest Avro GET 200도 관측했다. 이어진 비밀번호 직접 로그인 SQL 실행 구간에는 두 Avro의 신규 GET이 관측되지 않았다. |

| ID | ITEM_NAME | QUANTITY | STATUS |
| ---: | --- | ---: | --- |
| 1 | ENGINE | 100 | PASS |
| 2 | SENSOR | 200 | PASS |
| 3 | RADAR | 300 | FAIL |
| 4 | ANTENNA | 400 | PASS |
| 5 | CONTROL_UNIT | 500 | FAIL |

MinIO의 403과 요청 ID는 요청이 저장소에 도착했다는 증거다. Oracle에서 `ORA-24247`이 발생하고 같은 시간에 DNS 질의나 MinIO 요청이 없었다면, 해당 호출에 대해서는 Oracle 안에서 적용된 호스트·Wallet 권한과 호출 주체를 먼저 확인한다. 이 재현에서 Native SQL 성공 여부는 마지막 두 SQL 단계로 판정한다.

시험 Wallet에는 신뢰 CA 2개가 있었고 사용자 인증서는 0개였다. 서비스 소유자에게 Wallet 권한을 추가하지 않고도 루트 호스트 ACE 적용 후 Oracle 서명 읽기에 성공했다.
