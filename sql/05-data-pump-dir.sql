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
