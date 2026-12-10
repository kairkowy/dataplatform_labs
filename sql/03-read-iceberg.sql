whenever sqlerror exit sql.sqlcode
set lines 220 pages 80 long 20000
select sys_context('USERENV','SESSION_USER') login_user, sys_context('USERENV','PROXY_USER') proxy_user,
       sys_context('USERENV','CON_NAME') pdb from dual;
-- Polaris에서 현재 스냅샷 ID와 메타데이터 URL을 얻는다.
select json_value(metadata,'$.tableDetails.metadataLocationURL') metadata_uri,
       json_value(metadata,'$.tableDetails.metadataDetails.metadata."current-snapshot-id"') snapshot_id
from table(dbms_catalog.get_tables(catalog_name=>'MINIO_NATIVE_ONPREM',schema_name=>'NATIVE_POC',
                                   table_name=>'ACCESS_TEST',column_flags=>8));
select dbms_catalog.generate_table_select('MINIO_NATIVE_ONPREM','NATIVE_POC','ACCESS_TEST') generated_sql from dual;

variable rows_out refcursor
variable totals refcursor
declare
  stmt clob;
begin
  -- 생성된 SELECT의 끝 세미콜론을 제거해 하위 쿼리로 실행한다. 행 조회와 집계 모두 실제 객체를 읽는다.
  stmt:=regexp_replace(dbms_catalog.generate_table_select('MINIO_NATIVE_ONPREM','NATIVE_POC','ACCESS_TEST'),
                       ';[[:space:]]*$', '');
  open :rows_out for 'select id,item_name,quantity,status from ('||stmt||') order by id';
  open :totals for
    'select count(*) rows_read, sum(quantity) quantity, count(case when status=''PASS'' then 1 end) passed,
     count(case when status=''FAIL'' then 1 end) failed from ('||stmt||')';
end;
/
print rows_out
print totals
exit success
