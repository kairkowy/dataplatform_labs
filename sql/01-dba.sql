-- sqlplus / as sysdba 세션에서 실행한다. IBG_POC와 로그의 OS 디렉터리를 먼저 준비한다.
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
ALTER SESSION SET CONTAINER = CDB$ROOT;
SHOW CON_NAME
-- 루트에서는 DBMS_CLOUD 공통 서비스 계정만 HTTPS 권한을 받는다.
@@https-ace.sql C##CLOUD$SERVICE

ALTER SESSION SET CONTAINER = ORCLPDB2;
SHOW CON_NAME
GRANT CREATE SESSION, CREATE TABLE, CREATE VIEW, CREATE JOB TO IBG_POC;
GRANT ADPUSER TO IBG_POC;
GRANT EXECUTE ON C##CLOUD$SERVICE.DBMS_CLOUD TO IBG_POC;
GRANT EXECUTE ON C##ADP$SERVICE.DBMS_CATALOG TO IBG_POC;
GRANT EXECUTE ON C##ADP$SERVICE.DBMS_SHARE TO IBG_POC;

-- 새 PDB에 로그 디렉터리 객체를 만든다. 기존 객체는 원래 경로를 유지한다.
CREATE DIRECTORY IF NOT EXISTS ICEBERG_LAB_LOG AS '/home/oracle/iceberg-lab/external-logs';
SELECT directory_path FROM dba_directories WHERE directory_name = 'ICEBERG_LAB_LOG';
-- 위 경로를 확인한 뒤 README의 GRANT READ, WRITE 문을 직접 실행한다.

-- 이 PDB에서는 서비스 계정과 직접 로그인할 실습 계정에 각각 적용한다.
@@https-ace.sql C##CLOUD$SERVICE
@@https-ace.sql IBG_POC
SELECT host, principal, privilege, lower_port, upper_port
FROM dba_host_aces
WHERE principal IN ('C##CLOUD$SERVICE', 'IBG_POC') AND privilege = 'HTTP'
  AND lower_port = 443 AND upper_port = 443
  AND host IN ('polaris-443.native-iceberg.test', 'iceberg-native-poc.s3.amazonaws.com',
               'iceberg-native-poc.s3.us-east-1.amazonaws.com')
ORDER BY host, principal;
