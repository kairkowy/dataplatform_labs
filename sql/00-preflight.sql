whenever sqlerror exit sql.sqlcode
set lines 200 pages 70
select sys_context('USERENV','CON_NAME') container_name from dual;
select banner_full from v$version;
select name, open_mode from v$pdbs order by con_id;
select con_id, owner, object_name, object_type, status from cdb_objects
where object_name in ('DBMS_CLOUD','DBMS_SHARE','DBMS_CATALOG')
and object_type in ('PACKAGE','PACKAGE BODY') order by con_id, object_name, object_type;
select property_name, property_value from database_properties where property_name='SSL_WALLET';
select patch_id, status, action, action_time from dba_registry_sqlpatch order by action_time desc;
exit success
