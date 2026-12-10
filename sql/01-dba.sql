-- SYSDBA로 CDB$ROOT에서 시작한다. 공통 서비스 계정에 필요한 Wallet과 호스트 ACE를 먼저 설정한다.
whenever sqlerror exit sql.sqlcode rollback
set verify off serveroutput on
begin
  if sys_context('USERENV','CON_NAME') <> 'CDB$ROOT' then
    raise_application_error(-20001,'Start in CDB$ROOT');
  end if;
end;
/
@@wallet.sql
@@https-ace.sql
alter session set container=ORCLPDB2;
@@wallet.sql
-- 여기서부터 ORCLPDB2의 로컬 사용자 IBG_POC에 패키지 실행 권한과 실습 객체 생성 권한을 부여한다.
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
    execute immediate 'create directory ICEBERG_LAB_LOG as '||dbms_assert.enquote_literal('/home/oracle/iceberg-lab/external-logs');
  elsif existing_path <> '/home/oracle/iceberg-lab/external-logs' then
    raise_application_error(-20005,'Existing ICEBERG_LAB_LOG points to a different path');
  end if;
end;
/
-- 외부 테이블 로그를 쓸 디렉터리다. 실제 OS 경로에도 Oracle 계정의 쓰기 권한이 필요하다.
grant read, write on directory ICEBERG_LAB_LOG to IBG_POC;
@@https-ace.sql
select host, lower_port, upper_port, principal, privilege from dba_host_aces
where principal in ('IBG_POC','C##CLOUD$SERVICE')
and host in ('polaris-443.native-iceberg.test','iceberg-native-poc.s3.amazonaws.com','iceberg-native-poc.s3.us-east-1.amazonaws.com') order by host,principal,privilege;
exit success
