-- New lab objects, run once as IBG_POC. Args: regional bucket host, PARQUET_URI from seed.py.
whenever sqlerror exit sql.sqlcode
set verify off lines 200
variable meta_uri varchar2(4000)
variable parquet_uri varchar2(4000)
begin
  select json_value(metadata,'$.tableDetails.metadataLocationURL') into :meta_uri
  from table(dbms_catalog.get_tables(catalog_name=>'ICEBERG_LAB',schema_name=>'NATIVE_POC',
                                     table_name=>'ACCESS_TEST',column_flags=>8));
  :parquet_uri := '&2';
  if :meta_uri is null or instr(:meta_uri,'https://&1/')<>1
     or instr(:parquet_uri,'https://&1/iceberg/')<>1 or not regexp_like(:parquet_uri,'[.]parquet$') then
    raise_application_error(-20004,'Check the regional bucket host and PARQUET_URI');
  end if;
end;
/
-- Read the actual MinIO object bytes using the S3 credential.
select dbms_lob.getlength(b) bytes, json_value(b,'$."current-snapshot-id"') snapshot_id
from (select dbms_cloud.get_object(credential_name=>'MINIO_READ_CRED',object_uri=>:meta_uri) b from dual);

-- Bind the entire Iceberg snapshot through its metadata file.
begin
  execute immediate q'~create table XT_ACCESS_ICEBERG
    (ID number(20), ITEM_NAME varchar2(4000 byte), QUANTITY number(20), STATUS varchar2(4000 byte))
    organization external (type oracle_bigdata default directory ICEBERG_LAB_LOG
    access parameters (
com.oracle.bigdata.credential.name=MINIO_READ_CRED
com.oracle.bigdata.fileformat=parquet
com.oracle.bigdata.access_protocol=iceberg
    ) location (~' || dbms_assert.enquote_literal('iceberg:'||:meta_uri) || '))';
end;
/
create view V_ACCESS_TEST as
select id,item_name,quantity,status from XT_ACCESS_ICEBERG;

-- Bind just one Parquet object as an independent external table.
begin
  execute immediate q'~create table XT_ACCESS_FILE
    (ID number(20), ITEM_NAME varchar2(4000 byte), QUANTITY number(20), STATUS varchar2(4000 byte))
    organization external (type oracle_bigdata default directory ICEBERG_LAB_LOG
    access parameters (
com.oracle.bigdata.credential.name=MINIO_READ_CRED
com.oracle.bigdata.fileformat=parquet
    ) location (~' || dbms_assert.enquote_literal(:parquet_uri) || '))';
end;
/
create view V_ACCESS_FILE as
select id,item_name,quantity,status from XT_ACCESS_FILE;

select * from V_ACCESS_TEST order by id;
select status,count(*) rows_read,sum(quantity) quantity from V_ACCESS_TEST group by status order by status;
select count(*) file_rows,sum(quantity) file_quantity from V_ACCESS_FILE;
exit success
