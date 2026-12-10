# Oracle DB 서버 구성과 SQL*Plus 실습

DB서버 VM `db-26-2`(`10.0.19.2`)에서 진행한다. 이미 구축된 환경은 바로 아래의 조회만 실행한다. 처음 구성할 때는 6단계부터 시작한다. [README의 단계별 SQL 전체 원문](../README.md#oracle)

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

첫 쿼리는 5행, 두 번째는 `5 / 1500`을 반환한다. 상태별 합계까지 보려면 같은 세션에서 `@sql/06-query-views.sql`을 실행한다. [조회 SQL 전체](../README.md#code-06-query-views)

<a id="oracle"></a>

## 6. Oracle DB 서버 구성

DB서버 VM `db-26-2`(`10.0.19.2`)에서 OS 계정 `oracle`로 진행한다. 기존 검증 환경에서 데이터만 볼 때는 [바로 조회](#live-sql)로 이동한다.

### 6-1. SYSDBA 접속과 설치 상태 확인

저장소 루트의 OS 셸에서 다음을 실행한다.

```bash
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus / as sysdba
```

이제 `SQL>`에서 실행한다. `00-preflight.sql`은 `CDB$ROOT`와 `ORCLPDB2`의 패키지와 Wallet을 조회하고 루트로 돌아온다.

```sql
SHOW USER
SHOW CON_NAME
@sql/00-preflight.sql
```

`ORCLPDB2`가 `READ WRITE`이고 `DBMS_CLOUD`, `DBMS_SHARE`, `DBMS_CATALOG`의 명세와 본문이 두 컨테이너에서 모두 `VALID`이면 6-2로 간다. 패키지가 없는 **신규 실습 CDB**에서는 별도 OS 셸에서 다음 설치를 진행한 뒤 SQL*Plus에서 `@sql/00-preflight.sql`을 다시 실행한다. catcon은 CDB 및 PDB에 적용된다. [Oracle DBMS_CLOUD 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/installing-dbms_cloud.html) · [Data Studio 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/data-studio-family-packages.html)

```bash
bash scripts/oracle-packages.sh
```

<a id="src-dba"></a>

[버전·PDB·패키지 조회](../sql/00-preflight.sql)

[오프라인 패키지 설치](../scripts/oracle-packages.sh)

### 6-2. HTTPS Wallet과 로그 디렉터리

별도 OS 셸에서 `oracle`로 실행한다. 검증 환경의 Wallet은 `/home/oracle/wallets/ssl`이다. 기존 환경에서는 `orapki wallet display`로 내부 CA를 먼저 확인한다. 새 Wallet 또는 해당 CA가 없는 Wallet에만 `add`를 실행한다.

```bash
install -d -m 0700 /home/oracle/iceberg-lab/external-logs
install -d -m 0700 /home/oracle/wallets/ssl
test -f /home/oracle/wallets/ssl/ewallet.p12 || orapki wallet create -wallet /home/oracle/wallets/ssl -auto_login
orapki wallet display -wallet /home/oracle/wallets/ssl -summary
# 해당 CA가 없을 때 한 번 실행한다.
orapki wallet add -wallet /home/oracle/wallets/ssl -trusted_cert -cert /home/oracle/native-iceberg-poc/certs/native-poc-ca.crt
```

6-1의 `ROOT_WALLET` 또는 `PDB_WALLET`이 비어 있으면 SYSDBA의 `SQL>`에서 **해당 컨테이너의 두 줄만** 실행한다. 값이 있으면 표시된 Wallet에 내부 CA가 등록되어 있는지 확인한다. 검증 VM은 두 컨테이너 모두 이미 설정되어 있다. [Oracle Wallet 검증](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/verify-configuration-dbms_cloud.html)

```sql
-- ROOT_WALLET이 비어 있을 때
ALTER SESSION SET CONTAINER = CDB$ROOT;
@sql/wallet.sql

-- PDB_WALLET이 비어 있을 때
ALTER SESSION SET CONTAINER = ORCLPDB2;
@sql/wallet.sql
```

[현재 컨테이너의 Wallet 설정](../sql/wallet.sql)

### 6-3. 실습 사용자, 디렉터리 권한과 HTTPS ACL

6-1의 사용자 조회가 0행인 신규 환경에서만 다음 SQL을 실행한다. `PASSWORD` 명령이 새 비밀번호를 두 번 묻는다.

```sql
ALTER SESSION SET CONTAINER = ORCLPDB2;
CREATE USER IBG_POC NO AUTHENTICATION DEFAULT TABLESPACE USERS QUOTA 100M ON USERS;
PASSWORD IBG_POC
```

이어서 SYSDBA의 `SQL>`에서 다음 파일을 실행한다. 스크립트가 루트의 공통 서비스 계정에 먼저 권한을 주고, `ORCLPDB2`로 이동해 서비스 계정과 `IBG_POC`에 필요한 권한을 준다. 마지막 세션 위치는 `ORCLPDB2`다.

```sql
@sql/01-dba.sql
SHOW CON_NAME
SELECT directory_path FROM dba_directories WHERE directory_name = 'ICEBERG_LAB_LOG';
```

출력 경로가 `/home/oracle/iceberg-lab/external-logs`이고 앞서 준비한 전용 로그 디렉터리임을 확인한 뒤 실행한다.

```sql
GRANT READ, WRITE ON DIRECTORY ICEBERG_LAB_LOG TO IBG_POC;
```

`https-ace.sql`의 인수는 권한을 받을 계정이다. `01-dba.sql`이 세 호스트의 HTTPS 443 ACE에 적용할 계정을 지정한다. [Oracle 서비스 계정 ACE](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/configure-dateabase-aces-for-dbms_cloud.html)

[루트와 PDB의 권한 구성](../sql/01-dba.sql)

[HTTPS 호스트 ACE 패키지 호출](../sql/https-ace.sql)

<a id="queries"></a>

## 7. IBG_POC로 카탈로그 마운트와 파일 조회

SQL*Plus에서 `ORCLPDB2` 서비스로 직접 접속한다. 아래 작업은 모두 이 세션에서 진행한다. DB 비밀번호는 SQL*Plus가 물을 때 입력한다.

```sql
CONNECT IBG_POC@//127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com
SHOW USER
SHOW CON_NAME
```

### 7-1. 자격 증명과 카탈로그 마운트

먼저 기존 설정을 조회한다. 검증 VM에서 두 Credential이 활성화되어 있고 `MINIO_NATIVE_ONPREM` 마운트가 활성 상태면 [현재 스냅샷 조회](#snapshot)로 진행한다.

```sql
SELECT credential_name, enabled FROM user_credentials
WHERE credential_name IN ('NATIVE_POLARIS_SERVICE_CRED', 'NATIVE_MINIO_CRED');
SELECT catalog_name, is_enabled FROM user_mounted_catalogs
WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
```

신규 구성에서는 `SQL>`에서 다음 두 파일을 실행한다. 첫 파일은 Polaris OAuth secret, MinIO 읽기 access key ID, secret key 순서로 숨겨 입력받는다. 이 SQL*Plus 예제는 앞의 설치 스크립트에서 설정한 형식의 키를 사용한다. 비밀값은 파일에 적지 않는다. 두 번째 파일은 해당 자격 증명을 마운트에 연결한다. 결과에 `NATIVE_POC / ACCESS_TEST`가 나오면 완료다. [SQL*Plus ACCEPT](https://docs.oracle.com/en/database/oracle/oracle-database/26/sqpug/ACCEPT.html) · [Oracle DBMS_CATALOG](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_catalog.html)

```sql
@sql/credentials.sql
@sql/02-mount.sql
```

<a id="src-sql"></a>

[Polaris OAuth와 MinIO S3 Credential 등록](../sql/credentials.sql)

[Iceberg REST 카탈로그 마운트](../sql/02-mount.sql)

<a id="snapshot"></a>

### 7-2. 현재 Iceberg 스냅샷 조회

`@sql/03-read-iceberg.sql`을 실행한다. 첫 `SELECT`는 Polaris의 스냅샷 ID와 메타데이터 주소를, 다음 `SELECT … FROM EXTERNAL`은 조회 시점의 실제 행을 반환한다. 외부 테이블이나 뷰를 미리 만들 필요가 없다.

```sql
@sql/03-read-iceberg.sql
```

[현재 스냅샷과 실제 행 조회](../sql/03-read-iceberg.sql)

다른 테이블에 맞는 `FROM EXTERNAL` 구문이 필요할 때는 아래처럼 Oracle이 생성한 SQL을 출력한다. 테이블명과 스키마가 달라지면 이 결과를 사용한다.

```sql
SET LONG 100000 LONGCHUNKSIZE 100000 LINESIZE 32767
SELECT DBMS_CATALOG.GENERATE_TABLE_SELECT('MINIO_NATIVE_ONPREM', 'NATIVE_POC', 'ACCESS_TEST')
       AS generated_sql FROM dual;
```

<a id="views"></a>

### 7-3. 객체 파일을 연결하고 뷰 만들기

`IBG_POC`의 `SQL>`에서 객체가 있는지 확인한다. 검증 VM에는 네 객체가 이미 있으므로 [뷰 조회](#result)로 바로 진행한다.

```sql
SELECT object_name, object_type, status FROM user_objects
WHERE object_name IN ('XT_ACCESS_ICEBERG', 'XT_ACCESS_FILE', 'V_ACCESS_TEST', 'V_ACCESS_FILE')
ORDER BY object_name;
```

새로 구축할 때는 아래 파일을 한 번 실행한다. 일부 객체만 존재하면 먼저 04 스크립트 상단의 메타데이터 조회까지 실행한 뒤, 누락된 객체의 DDL만 실행한다. `COLUMN … NEW_VALUE`가 현재 메타데이터 주소를 다음 SQL에 전달한다. 먼저 파일 읽기에 성공해야 테이블을 생성한다. `XT_ACCESS_FILE`의 Parquet URI는 이 실습의 실제 값이다. 새 데이터셋이면 `seed.py`가 출력한 `PARQUET_URI`를 사용한다.

```sql
@sql/04-objects-and-views.sql
```

[메타데이터 읽기와 외부 테이블·뷰 DDL](../sql/04-objects-and-views.sql)

`V_ACCESS_TEST`는 생성 때 지정한 메타데이터 스냅샷, `V_ACCESS_FILE`은 지정한 Parquet 파일 한 개를 읽는다. 새 Iceberg 커밋을 바로 확인하려면 7-2의 SELECT를 실행한다. [Oracle Iceberg 외부 테이블](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/oracle_bigdata-accessing-apache-iceberg.html)

<a id="result"></a>

## 8. 뷰 조회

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

두 뷰 모두 5행·합계 1,500이다. 상태별로 `PASS 3행 / 700`, `FAIL 2행 / 800`이다.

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

[디렉터리 조회 스크립트](../sql/05-data-pump-dir.sql)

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
