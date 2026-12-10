-- SYSDBA로 실행한다. 인수는 대상 PDB, 작업 모드, OS 절대 경로 순이다. 경로를 쓰지 않는 모드는 -를 전달한다.
whenever oserror exit failure
whenever sqlerror exit sql.sqlcode rollback
set verify off
set linesize 220
set pagesize 60
column directory_name format a20
column directory_path format a110
column grantee format a24
define target_pdb=&1
define operation=&2
define dp_path=&3
begin
  if upper('&&target_pdb') <> 'ORCLPDB2' then raise_application_error(-20010,'Expected ORCLPDB2'); end if;
end;
/
alter session set container=ORCLPDB2;
set serveroutput on
select sys_context('USERENV','CON_NAME') as current_pdb from dual;
declare
  operation varchar2(32) := upper('&&operation');
  requested_path varchar2(4000) := '&&dp_path';
  current_path varchar2(4000);
  user_count number;
begin
  if sys_context('USERENV','CON_NAME') in ('CDB$ROOT','PDB$SEED')
     or sys_context('USERENV','CON_NAME') <> 'ORCLPDB2' then
    raise_application_error(-20010,'Use the target application PDB');
  end if;
  if operation not in ('CHECK','GRANT_EXISTING','CREATE_AND_GRANT') then
    raise_application_error(-20011,'Use CHECK, GRANT_EXISTING or CREATE_AND_GRANT');
  end if;
  select max(directory_path) into current_path from dba_directories where directory_name='DATA_PUMP_DIR';
  dbms_output.put_line('PDB='||sys_context('USERENV','CON_NAME')||
                       ' DATA_PUMP_DIR='||nvl(current_path,'(missing)'));
  if operation <> 'CHECK' then
    select count(*) into user_count from dba_users where username='IBG_POC';
    if user_count <> 1 then raise_application_error(-20012,'Create the PDB user IBG_POC first'); end if;
    -- CHECK는 조회만 한다. GRANT_EXISTING은 기존 경로에 권한을 부여하고 CREATE_AND_GRANT는 새 디렉터리 객체를 만든다.
    if operation='CREATE_AND_GRANT' then
      if current_path is not null then
        raise_application_error(-20013,'Directory already exists; review its path with CHECK');
      end if;
      if not regexp_like(requested_path,'^/[A-Za-z0-9_./-]+$')
         or regexp_like(requested_path,'(^|/)[.][.]?(/|$)') or requested_path='/' then
        raise_application_error(-20014,'Provide the prepared absolute Linux directory path');
      end if;
      -- OS 디렉터리를 먼저 준비한다. CREATE DIRECTORY는 해당 경로를 가리키는 DB 객체만 만든다.
      execute immediate 'create directory DATA_PUMP_DIR as ' || dbms_assert.enquote_literal(requested_path);
    elsif current_path is null then
      raise_application_error(-20015,'DATA_PUMP_DIR is missing; review PDB provisioning first');
    end if;
    execute immediate 'grant read, write on directory DATA_PUMP_DIR to IBG_POC';
  end if;
end;
/
select directory_name,directory_path from dba_directories where directory_name='DATA_PUMP_DIR';
select grantee,privilege,grantable from dba_tab_privs
where type='DIRECTORY' and table_name='DATA_PUMP_DIR' and grantee='IBG_POC'
order by privilege;
exit success
