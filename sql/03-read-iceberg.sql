whenever sqlerror exit sql.sqlcode
set lines 220 pages 80 long 20000
select sys_context('USERENV','SESSION_USER') login_user, sys_context('USERENV','PROXY_USER') proxy_user,
       sys_context('USERENV','CON_NAME') pdb from dual;
select json_value(metadata,'$.tableDetails.metadataLocationURL') metadata_uri,
       json_value(metadata,'$.tableDetails.metadataDetails.metadata."current-snapshot-id"') snapshot_id
from table(dbms_catalog.get_tables(catalog_name=>'ICEBERG_LAB',schema_name=>'NATIVE_POC',
                                   table_name=>'ACCESS_TEST',column_flags=>8));
select dbms_catalog.generate_table_select('ICEBERG_LAB','NATIVE_POC','ACCESS_TEST') generated_sql from dual;

variable rows_out refcursor
variable totals refcursor
declare
  stmt clob;
begin
  stmt:=regexp_replace(dbms_catalog.generate_table_select('ICEBERG_LAB','NATIVE_POC','ACCESS_TEST'),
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
