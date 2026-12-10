whenever sqlerror exit sql.sqlcode
set lines 200 pages 70
-- CDB 루트에서 버전과 대상 PDB의 열림 상태를 확인한다.
select sys_context('USERENV','CON_NAME') container_name from dual;
select banner_full from v$version;
select name, open_mode from v$pdbs order by con_id;
-- 패키지 명세와 본문이 모두 VALID인지 컨테이너별로 확인한다.
select con_id, owner, object_name, object_type, status from cdb_objects
where object_name in ('DBMS_CLOUD','DBMS_SHARE','DBMS_CATALOG')
and object_type in ('PACKAGE','PACKAGE BODY') order by con_id, object_name, object_type;
select property_name, property_value from database_properties where property_name='SSL_WALLET';
select patch_id, status, action, action_time from dba_registry_sqlpatch order by action_time desc;
exit success
