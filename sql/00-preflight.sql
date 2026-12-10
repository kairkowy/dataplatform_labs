-- DB서버에서 sqlplus / as sysdba로 접속한 뒤 실행한다.
SET LINESIZE 180 PAGESIZE 100
COLUMN container_name FORMAT A12
COLUMN owner FORMAT A20
COLUMN object_name FORMAT A16
COLUMN root_wallet FORMAT A50
COLUMN pdb_wallet FORMAT A50
ALTER SESSION SET CONTAINER = CDB$ROOT;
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
-- Wallet은 컨테이너별 설정이다. 두 컨테이너의 현재 경로를 확인한다.
SELECT property_value AS root_wallet FROM database_properties WHERE property_name = 'SSL_WALLET';
ALTER SESSION SET CONTAINER = ORCLPDB2;
SELECT property_value AS pdb_wallet FROM database_properties WHERE property_name = 'SSL_WALLET';
SELECT username FROM dba_users WHERE username = 'IBG_POC';
ALTER SESSION SET CONTAINER = CDB$ROOT;
