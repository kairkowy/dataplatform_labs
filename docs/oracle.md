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
