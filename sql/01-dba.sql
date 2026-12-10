-- Args: PDB, wallet path, Polaris host, global bucket host, regional bucket host, private external log path.
whenever sqlerror exit sql.sqlcode rollback
set verify off serveroutput on
define pdb=&1
define wallet=&2
define polaris=&3
define global_bucket=&4
define regional_bucket=&5
define log_path=&6
begin
  if sys_context('USERENV','CON_NAME') <> 'CDB$ROOT' then
    raise_application_error(-20001,'Start in CDB$ROOT');
  end if;
end;
/
@@wallet.sql
define who=C##CLOUD$SERVICE
@@https-ace.sql
alter session set container=&&pdb;
@@wallet.sql
-- The local IBG_POC user must already exist in this PDB.
grant create session, create table, create view, create job to IBG_POC;
grant ADPUSER to IBG_POC;
grant execute on C##CLOUD$SERVICE.DBMS_CLOUD to IBG_POC;
grant execute on C##ADP$SERVICE.DBMS_CATALOG to IBG_POC;
grant execute on C##ADP$SERVICE.DBMS_SHARE to IBG_POC;
declare
  existing_path varchar2(4000);
begin
  select max(directory_path) into existing_path from dba_directories where directory_name='ICEBERG_LAB_LOG';
  if existing_path is null then
    execute immediate 'create directory ICEBERG_LAB_LOG as '||dbms_assert.enquote_literal('&&log_path');
  elsif existing_path <> '&&log_path' then
    raise_application_error(-20005,'Existing ICEBERG_LAB_LOG points to a different path');
  end if;
end;
/
grant read, write on directory ICEBERG_LAB_LOG to IBG_POC;
@@https-ace.sql
define who=IBG_POC
@@https-ace.sql
select host, lower_port, upper_port, principal, privilege from dba_host_aces
where principal in ('IBG_POC','C##CLOUD$SERVICE')
and host in ('&&polaris','&&global_bucket','&&regional_bucket') order by host,principal,privilege;
exit success
