# Oracle DB 구성과 SQL*Plus 조회

[서비스별 전체 구축 가이드](../README.md#prepare) · [Polaris 키 생성·조회](../README.md#polaris-client-secret)

<a id="oracle"></a>
<a id="src-dba"></a>

## 5. Oracle DB 구성

원천 파일 실습은 [Polaris 카탈로그를 파일 목록 뷰로 연결](../README.md#inventory-mount) → [선택한 CSV를 외부 테이블로 연결](../README.md#inventory-csv) → [SQL*Plus 조회](../README.md#inventory-query) 순서로 진행한다.

**구성 서버**　DB서버 VM `db-26-2` · 공인 IP `***.***.***.***` · 내부 IP `10.0.19.2`. SQL*Plus에 접속한 뒤 각 단계의 SQL 블록을 위에서 아래로 실행합니다.

| 작업 | 실행 계정과 위치 | 확인할 결과 |
| --- | --- | --- |
| 패키지와 Wallet 확인 | `SYS AS SYSDBA` · `CDB$ROOT`와 `ORCLPDB2` | 세 패키지가 `VALID`이고 두 컨테이너의 Wallet 경로를 확인할 수 있습니다. |
| 실습 계정과 로그 디렉터리 구성 | `SYS AS SYSDBA` · `ORCLPDB2` | `IBG_POC`가 패키지를 실행하고 전용 디렉터리에 로그를 쓸 수 있습니다. |
| HTTPS 권한 구성 | `SYS AS SYSDBA` · 루트, 이어서 PDB | Polaris·MinIO 세 호스트에 대해 루트는 서비스 계정, PDB는 서비스 계정과 `IBG_POC`의 443 권한이 보입니다. |

이미 구성된 검증 VM에서는 [파일 목록과 CSV 조회](../README.md#inventory-query)를 실행합니다. [5-5의 기존 뷰 조회](#live-sql)는 장비 수량 예제입니다.

<a id="code-00-preflight"></a>

### 5-1. Oracle Data Studio 설치와 패키지 확인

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

SQL*Plus에서 5-1의 조회를 다시 실행해 CDB와 PDB에서 `DBMS_CLOUD`, `DBMS_CATALOG`, `DBMS_SHARE`의 명세와 본문이 모두 `VALID`인지 확인한다.

<a id="code-wallet"></a>

### 5-2. HTTPS Wallet과 외부 테이블 로그 디렉터리 준비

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

### 5-3. ORCLPDB2의 실습 사용자와 권한 구성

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

### 5-4. 루트와 PDB의 HTTPS 권한 구성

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
```text
PRINCIPAL                      HOST                                                         LOWER_PORT UPPER_PORT PRIVILEGE
------------------------------ ------------------------------------------------------------ ---------- ---------- ------------------------------
C##CLOUD$SERVICE               iceberg-native-poc.s3.amazonaws.com                                 443        443 HTTP
C##CLOUD$SERVICE               iceberg-native-poc.s3.us-east-1.amazonaws.com                       443        443 HTTP
C##CLOUD$SERVICE               polaris-443.native-iceberg.test                                     443        443 HTTP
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

<a id="queries"></a>
<a id="src-sql"></a>

<a id="live-sql"></a>

### 5-5. IBG_POC 접속과 기존 뷰 조회 · 신규 카탈로그 마운트

DB서버 VM `db-26-2`에서 `IBG_POC`로 `ORCLPDB2`에 직접 접속합니다. 검증 VM은 접속 후 기존 뷰를 바로 조회할 수 있습니다. 신규 구축에서는 접속을 확인한 뒤 자격 증명과 마운트를 구성합니다.

#### SQL*Plus로 ORCLPDB2 접속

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

**기존 뷰 조회.** `V_ACCESS_TEST`와 `V_ACCESS_FILE`이 있는 검증 VM에서는 다음 두 문장을 실행합니다.

```sql
SELECT id, item_name, quantity, status FROM v_access_test ORDER BY id;
SELECT COUNT(*) AS row_count, SUM(quantity) AS total_quantity FROM v_access_file;
```

첫 쿼리는 Iceberg 스냅샷의 5행을, 두 번째 쿼리는 MinIO의 Parquet 파일에서 `ROW_COUNT = 5`, `TOTAL_QUANTITY = 1500`을 반환합니다. 상태별 수량은 [5-8의 집계 SQL](#code-06-query-views)에서 확인할 수 있습니다.

<a id="credential-status"></a>

#### 자격 증명과 카탈로그 마운트 상태 확인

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

새 환경에서 조회 결과가 없으면 아래 [자격 증명 등록](#code-credentials)부터 진행합니다. 자격 증명 두 개가 이미 활성화되어 있으면 [카탈로그 마운트](#code-02-mount)로, `MINIO_NATIVE_ONPREM`까지 활성화되어 있으면 [5-6의 현재 스냅샷 조회](#snapshot)로 이동합니다.

<a id="code-credentials"></a>

#### SQL*Plus에 Polaris와 MinIO 자격 증명 등록

[Polaris에서 발급한 client ID·secret](../README.md#polaris-client-secret)과 [MinIO Reader ID·secret](../README.md#storage-keys)을 준비한다.

**DB서버 VM `db-26-2`의 `IBG_POC@ORCLPDB2` SQL*Plus 세션에서 진행합니다.** 아래 입력은 신규 Oracle Credential을 만들 때 사용합니다. 다음 PL/SQL은 이미 있는 Credential을 유지하므로 발급 실습만으로 기존 마운트의 키가 바뀌지는 않습니다.

```sql
SET ECHO OFF
SET VERIFY OFF
SET HISTORY OFF
SET DEFINE ON
SPOOL OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
```

검증 DB에는 두 자격 증명이 모두 `ENABLED=TRUE`로 등록되어 있습니다. 이 경우 [카탈로그 마운트 확인](#code-02-mount)으로 이동합니다. 신규 등록 시 아래 명령을 한 블록씩 실행합니다. 새 MinIO Reader를 만든 환경은 발급 시 보관한 키를 사용합니다.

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

1. **신규 Reader의 client ID 입력.** [Oracle 전용 Polaris 키 발급](../README.md#polaris-client-secret)을 마친 `db-26-2`의 같은 Bash 셸에서 다음을 실행합니다. `$key_file`은 발급 명령이 출력한 `oracle_iceberg_reader.json` 파일의 전체 경로입니다.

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

마운트에서 원천 파일 실습은 `NATIVE_POC / FILE_INVENTORY`, 장비 예제는 `NATIVE_POC / ACCESS_TEST`를 확인합니다.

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

<a id="snapshot"></a>
<a id="code-03-read-iceberg"></a>

### 5-6. 현재 Iceberg 스냅샷과 실제 데이터 조회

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

### 5-7. MinIO 객체를 외부 테이블과 Oracle 뷰로 연결

<a id="object-json"></a>
<a id="access-parquet"></a>

#### ACCESS_TEST가 만든 Parquet 객체 읽기

[추가 실습의 샘플데이터 준비](../README.md#seed)에서 출력한 `PARQUET_URI` 중 하나를 사용한다. 아래 주소는 검증 VM의 실제 파일이다. 새로 커밋했다면 `DEFINE` 줄의 주소를 자신의 출력값으로 바꾼다. `IBG_POC@ORCLPDB2`에서 같은 주소로 파일을 읽고 외부 테이블을 만든다.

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

저장한 주소로 `DBMS_CLOUD.GET_OBJECT`를 호출하여 MinIO에서 객체 본문을 읽습니다. 검증 데이터에서는 `METADATA_BYTES = 1757`과 5-6에서 확인한 스냅샷 ID가 나옵니다.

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

### 5-8. 조회 결과와 장애 진단

`IBG_POC@ORCLPDB2`에서 다음 SELECT로 상세 행과 두 뷰의 집계를 확인한다.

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

실제 SQL 실행 구간에 MinIO는 DB서버 VM에서 버킷 호스트명으로 보낸 Parquet GET에 `200`, Polaris VM에서 내부 이름으로 보낸 메타데이터 GET에 `206`을 반환했다. [실제 배치 검증 기록](verification.md#current)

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
| 카탈로그 목록은 보이지만 파일 조회 실패 | [현재 스냅샷 조회](#snapshot)에서 반환한 리전 URL로 `DBMS_CLOUD.GET_OBJECT`를 확인하고 같은 시각의 MinIO 요청 호스트·상태 코드와 대조 |
| 외부 테이블 생성에서 `ORA-06564` | [객체와 뷰](#views)의 로그 디렉터리와 권한 확인. 기본 디렉터리를 참조하는 방식은 [DATA_PUMP_DIR 설정](#datapump) 확인 |

<a id="datapump"></a>

### 선택 구성 · DATA_PUMP_DIR

앞에서 만든 두 외부 테이블은 `ICEBERG_LAB_LOG`를 쓴다. `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`의 기본 디렉터리를 사용하는 경우에만 이 절을 진행한다. 새 OS 셸에서 `oracle`로 SQL*Plus를 연다.

```bash
sqlplus / as sysdba
```

<a id="code-05-data-pump-dir"></a>

#### PDB의 기본 디렉터리와 권한 확인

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

기본 디렉터리의 기존 파일 용도를 확인하고, `IBG_POC`에 읽기·쓰기를 허용할 때 실행한다.

```sql
GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
SELECT grantee, privilege FROM dba_tab_privs
WHERE type = 'DIRECTORY' AND table_name = 'DATA_PUMP_DIR' AND grantee = 'IBG_POC';
```

새 창고에서는 `file_uri_list`를 [샘플데이터 준비](../README.md#seed)의 `PARQUET_URI`로 바꾼다. 이제 `SQL>`에서 다시 `IBG_POC`로 접속한다. `XT_CLOUD_FILE`은 이 선택 예제에서 한 번 생성하는 테이블이다.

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
