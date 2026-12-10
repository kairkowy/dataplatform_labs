# Oracle 26ai DBA 설정과 IBG_POC 조회

카탈로그와 5행 예제 테이블이 준비되면 DB서버 VM에서 진행한다. DBA는 패키지·Wallet·호스트 권한을 구성하고, `IBG_POC`는 PDB에 직접 로그인해 마운트·조회·뷰 생성을 실행한다. [전체 구축 순서](../README.md#prepare) · [SQL 전체 원문](../README.md#src-sql)

Bash 예제는 저장소 루트에서 Oracle 소프트웨어 소유자 계정으로 실행한다. SQL*Plus 예제는 DBA 작업과 애플리케이션 소유자 작업을 나눠 실행한다. PDB 서비스명은 `lsnrctl services`로 확인한 실제 값을 `config/lab.env`에 넣는다.

## DBA 작업

### 1. 설치 상태 확인

```bash
source scripts/common.sh
echo "$ORACLE_HOME $ORACLE_SID"
lsnrctl services
sqlplus -L '/ as sysdba' @sql/00-preflight.sql
```

`CDB$ROOT`와 대상 PDB에 `C##CLOUD$SERVICE.DBMS_CLOUD`, `C##ADP$SERVICE.DBMS_CATALOG`, `C##ADP$SERVICE.DBMS_SHARE`가 있고 패키지와 본문이 `VALID`여야 한다. 대상 PDB는 `READ WRITE`여야 한다. `DBMS_CATALOG`을 포함한 Data Studio 설치는 23.26.2부터 제공되며, 원 실습은 23.26.4에서 수행했다. [Oracle Data Studio 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/data-studio-family-packages.html)

패키지가 빠진 **새 실습 CDB**에서는 Oracle Home에 포함된 스크립트를 사용한다. 아래 명령은 순서대로 `catclouduser.sql`, `dbms_cloud_install.sql`, `data_studio_install.sql`을 catcon으로 실행하며 각 단계의 로그를 확인한다. 이 설치는 CDB와 PDB들에 영향을 주므로 기존 DB에서는 해당 RU와 설치 범위를 DBA가 정한다. 이미 유효한 환경은 Wallet 단계로 간다. [Oracle DBMS_CLOUD 설치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/installing-dbms_cloud.html)

```bash
bash scripts/oracle-packages.sh
sqlplus -L '/ as sysdba' @sql/00-preflight.sql
```

### 2. 아웃바운드 HTTPS용 Wallet

DB서버 VM에서 [DNS·TLS 확인](private-dns.md)을 먼저 통과한다. `00-preflight.sql`과 대상 PDB의 `DATABASE_PROPERTIES`에서 `SSL_WALLET`을 확인한다. 기존 Wallet 경로가 있으면 이를 `WALLET_DIR`에 넣고 기존 인증서에 실습 CA를 추가한다. 다음은 **새 Wallet** 예제다. Oracle OS 계정이 해당 디렉터리에 쓸 수 있어야 한다.

```bash
source scripts/common.sh
sudo install -d -o "$(id -un)" -g "$(id -gn)" -m 0700 "$WALLET_DIR"
orapki wallet create -wallet "$WALLET_DIR" -auto_login
orapki wallet add -wallet "$WALLET_DIR" -trusted_cert -cert "$CA_FILE"
orapki wallet display -wallet "$WALLET_DIR" -summary
```

패스워드는 프롬프트에서 입력한다. 여러 CA를 사용하면 루트와 필요한 중간 CA의 공개 인증서를 파일별로 추가한다. 다음 단계가 `SSL_WALLET`에 지정하는 값은 서버 측 절대 경로다. 별도의 클라이언트 인증서를 사용하지 않는 이 실습에서는 CA 신뢰로 서버를 검증한다. [Oracle DBMS_CLOUD 구성 검증](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/verify-configuration-dbms_cloud.html)

### 3. PDB 사용자와 루트·PDB 권한

`SYSDBA`로 대상 PDB에 접속한다. 아래 `ORCLPDB2` 및 `USERS`를 실제 PDB·실습용 테이블스페이스 이름으로 바꾼다. **신규 사용자**일 때만 아래를 실행한다. SQL*Plus `PASSWORD`가 새 패스워드를 두 번 묻는다.

```sql
ALTER SESSION SET CONTAINER=ORCLPDB2;
CREATE USER IBG_POC NO AUTHENTICATION DEFAULT TABLESPACE USERS QUOTA 100M ON USERS;
PASSWORD IBG_POC
EXIT
```

새 루트 세션에서 스크립트를 실행한다. Wallet 경로가 기존 값과 다르면 멈추므로 먼저 운영자가 올바른 경로를 확인한다.

```bash
source scripts/common.sh
sudo install -d -o "$(id -un)" -g "$(id -gn)" -m 0700 "$DB_LOG_DIR"
sqlplus -L '/ as sysdba' @sql/01-dba.sql "$PDB" "$WALLET_DIR" "$POLARIS_HOST" "$GLOBAL_HOST" "$REGIONAL_HOST" "$DB_LOG_DIR"
```

스크립트는 루트의 `C##CLOUD$SERVICE`, PDB의 서비스 계정과 `IBG_POC`에 세 FQDN의 443 `HTTP` ACE를 구성한다. 전송은 HTTPS다. PDB 사용자에게 패키지 실행 및 테이블·뷰·갱신 작업 생성 권한을 준다. 외부 테이블의 `DEFAULT DIRECTORY`는 전용 `ICEBERG_LAB_LOG`로 지정한다. Oracle OS 계정의 디렉터리 쓰기 권한과 PDB 사용자의 `READ`, `WRITE`가 모두 필요하다. 이 RU에서는 `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`에 `logdir`를 지정해도 `DATA_PUMP_DIR` 확인에서 `ORA-06564`가 재현됐다. 6단계는 `DBMS_CLOUD.GET_OBJECT`로 객체를 읽고, 전용 디렉터리를 명시한 `ORGANIZATION EXTERNAL TYPE ORACLE_BIGDATA` DDL로 두 테이블을 만든다. 실제 PDB에서 이 경로를 검증했다. [Oracle 서비스 계정 ACE](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/configure-dateabase-aces-for-dbms_cloud.html) · [DBMS_CLOUD 형식 옵션](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_cloud.html)

기본 디렉터리를 사용하는 패키지 예제는 [DATA_PUMP_DIR 선택 구성](#datapump)에서 이어진다.

## IBG_POC 작업

### 4. Credential 생성과 카탈로그 마운트

DB서버 VM에 `python-oracledb`를 오프라인 설치한다. Python 예제는 패스워드를 숨겨 입력받아 PL/SQL 바인드로 전달한다. `POLARIS_OAUTH_CRED`는 토큰 엔드포인트에, `MINIO_READ_CRED`는 MinIO의 SigV4 읽기에 사용한다. [생성 코드와 PL/SQL](../scripts/credentials.py)

```bash
source scripts/common.sh
python3 -m venv ~/.venvs/iceberg-oracle
source ~/.venvs/iceberg-oracle/bin/activate
python -m pip install --no-index --find-links=/srv/offline/wheels oracledb
python3 scripts/credentials.py
sqlplus -L "IBG_POC@//$DB_HOST:$DB_PORT/$DB_SERVICE" @sql/02-mount.sql "$POLARIS_HOST" "$REGION"
```

SQL*Plus가 `IBG_POC` 패스워드를 묻는다. 마운트 이름은 `ICEBERG_LAB`, REST 엔드포인트는 `https://polaris.lake.test/api/catalog/v1/native_catalog`다. 결과에 `NATIVE_POC ACCESS_TEST`가 있어야 한다. 기존 마운트나 Credential 이름이 있으면 그 설정이 이 실습을 가리키는지 먼저 확인한다. [마운트 SQL](../sql/02-mount.sql) · [Oracle DBMS_CATALOG](https://docs.oracle.com/en/database/oracle/oracle-database/26/arpls/dbms_catalog.html)

### 5. Iceberg의 현재 스냅샷을 SQL로 조회

```bash
sqlplus -L "IBG_POC@//$DB_HOST:$DB_PORT/$DB_SERVICE" @sql/03-read-iceberg.sql
```

`GET_TABLES`에서 메타데이터 HTTPS URI와 스냅샷 ID를 읽고, `GENERATE_TABLE_SELECT`가 반환한 SQL을 열어 행과 집계를 출력한다. 이 SQL은 실제 파일을 읽는다. 테이블 목록이나 생성된 SQL 텍스트만 조회한 상태와 구분해 판정한다. 직접 비밀번호 로그인에서 `SESSION_USER=IBG_POC`, `PROXY_USER IS NULL`을 확인한다. [실행 SQL](../sql/03-read-iceberg.sql)

### 6. 객체 파일 연결과 Oracle 뷰

Polaris VM의 `seed.py`가 출력한 **실제 `PARQUET_URI`** 한 개를 복사한다. 파일명의 UUID와 메타데이터 버전은 구축할 때마다 달라진다.

```bash
source scripts/common.sh
read -rp 'PARQUET_URI from seed.py: ' parquet_uri
sqlplus -L "IBG_POC@//$DB_HOST:$DB_PORT/$DB_SERVICE" @sql/04-objects-and-views.sql "$REGIONAL_HOST" "$parquet_uri"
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

첫 번째 뷰의 기대값은 5행, 두 번째 쿼리는 `FAIL 2 / 800`, `PASS 3 / 700`이다. 파일 뷰는 지정한 파일에 있는 행만 반환한다. **새 Iceberg 커밋을 조회할 때는 5단계에서 SQL을 다시 생성한다.** 6단계의 Iceberg 외부 테이블은 생성 당시 metadata URI에 고정된다. 다른 버전을 게시하려면 새 이름으로 외부 테이블을 만들고 검증 후 뷰 대상을 바꾼다. 6단계는 새 이름에 한 번 실행하는 DDL이다. 일부 객체가 이미 있으면 `USER_OBJECTS`, `USER_EXTERNAL_TABLES`에서 확인하고 미완료 구문부터 진행한다. [객체·외부 테이블·뷰 SQL](../sql/04-objects-and-views.sql) · [Oracle Iceberg 외부 테이블 예제](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/oracle_bigdata-accessing-apache-iceberg.html) · [Oracle Parquet 외부 테이블](https://docs.oracle.com/en/database/oracle/oracle-database/26/lkhse/Query-Files-with-External-Tables.html)

<a id="datapump"></a>

## 선택 구성 · DATA_PUMP_DIR을 사용하는 DBMS_CLOUD 경로

현재 PoC PDB에서는 `DATA_PUMP_DIR` 객체가 이미 존재한다. 실습의 두 뷰는 `ICEBERG_LAB_LOG`를 사용한다. 기본 디렉터리를 참조하는 `DBMS_CLOUD.CREATE_EXTERNAL_TABLE`도 사용할 때는 DBA가 다음 순서로 적용한다. 이 권한의 범위는 해당 디렉터리의 파일 전체이므로 기존 덤프·로그의 용도를 먼저 확인한다. [Oracle의 DBMS_CLOUD 사용자 권한 예제](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/grant-minimal-privileges-user-role-use-dbms_cloud.html)

**1. 대상 PDB에서 경로와 현재 직접 권한을 조회한다.** 출력에 나온 물리 경로가 DB서버 VM에 있는지, Oracle OS 계정이 읽고 쓸 수 있는지도 확인한다.

```bash
source scripts/common.sh
sqlplus -L '/ as sysdba' @sql/05-data-pump-dir.sql "$PDB" CHECK -
# 위 출력의 절대 경로를 입력하고 Oracle OS 계정으로 확인한다.
read -rp 'DATA_PUMP_DIR physical path: ' dp_path
test -d "$dp_path" && test -r "$dp_path" && test -w "$dp_path" && test -x "$dp_path" && echo 'OS access OK'
```

**2. 객체가 있으면 기존 경로에 권한을 부여한다.** `GRANT_EXISTING`은 대상 PDB에서 아래 DDL을 실행한다. 마지막 조회에 `IBG_POC READ`, `IBG_POC WRITE`가 나오면 완료다.

```bash
sqlplus -L '/ as sysdba' @sql/05-data-pump-dir.sql "$PDB" GRANT_EXISTING -
```

```sql
GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
```

**3. 객체가 실제로 누락된 신규 실습 PDB에서만 생성한다.** Oracle은 일반적으로 PDB별 기본 Data Pump 경로를 제공한다. DBA가 누락 사유를 확인하고 신규 경로를 지정한 경우에 다음을 실행한다. OS 디렉터리를 먼저 만들고, 그 다음 Oracle 디렉터리 객체를 생성한다. 기존 객체가 발견되면 이 모드는 중단한다. [Oracle CREATE DIRECTORY](https://docs.oracle.com/en/database/oracle/oracle-database/26/sqlrf/CREATE-DIRECTORY.html) · [Oracle Data Pump의 파일 위치](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/oracle-data-pump-overview.html)

```bash
dp_path="/opt/oracle/iceberg/dpdump/$PDB"
sudo install -d -o "$(id -un)" -g "$(id -gn)" -m 0700 "$dp_path"
sqlplus -L '/ as sysdba' @sql/05-data-pump-dir.sql "$PDB" CREATE_AND_GRANT "$dp_path"
```

예시 PDB 이름을 `ORCLPDB2`로 두면 실행되는 DDL은 다음과 같다.

```sql
CREATE DIRECTORY DATA_PUMP_DIR AS '/opt/oracle/iceberg/dpdump/ORCLPDB2';
GRANT READ, WRITE ON DIRECTORY DATA_PUMP_DIR TO IBG_POC;
```

[DATA_PUMP_DIR 확인·생성·권한 부여 스크립트](../sql/05-data-pump-dir.sql)

기본 디렉터리 사용 권한을 부여한 환경에서는 `IBG_POC`로 다시 로그인해 다음 패키지 방식도 시험할 수 있다. SQL*Plus가 `parquet_uri`를 물으면 [예제 데이터 작성](../README.md#seed)에서 출력한 실제 HTTPS 파일 URI를 입력한다. `XT_CLOUD_FILE`은 이 예제 전용 신규 이름이다. 실제 PoC에서 상시 설치한 두 뷰는 객체·뷰 단계에서 지정한 전용 디렉터리를 사용한다. [Oracle의 Parquet 외부 테이블 예제](https://docs.oracle.com/en/database/oracle/oracle-database/26/sutil/oracle_bigdata-accessing-files.html)

```sql
BEGIN
  DBMS_CLOUD.CREATE_EXTERNAL_TABLE(
    table_name      => 'XT_CLOUD_FILE',
    credential_name => 'MINIO_READ_CRED',
    file_uri_list   => '&parquet_uri',
    format          => '{"type":"parquet"}');
END;
/
SELECT COUNT(*) AS file_rows, SUM(quantity) AS quantity FROM XT_CLOUD_FILE;
```
