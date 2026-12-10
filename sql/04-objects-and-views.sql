-- IBG_POC에서 최초 한 번 실행한다. 새로 생성한 데이터는 아래 Parquet 주소에 seed.py가 출력한 PARQUET_URI를 넣는다.
whenever sqlerror exit sql.sqlcode
set verify off lines 200
variable meta_uri varchar2(4000)
variable parquet_uri varchar2(4000)
begin
  if sys_context('USERENV','CON_NAME') <> 'ORCLPDB2' or sys_context('USERENV','SESSION_USER') <> 'IBG_POC' then
    raise_application_error(-20003,'Connect as IBG_POC in ORCLPDB2');
  end if;
  select json_value(metadata,'$.tableDetails.metadataLocationURL') into :meta_uri
  from table(dbms_catalog.get_tables(catalog_name=>'MINIO_NATIVE_ONPREM',schema_name=>'NATIVE_POC',
                                     table_name=>'ACCESS_TEST',column_flags=>8));
  :parquet_uri := 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet';
  if :meta_uri is null or instr(:meta_uri,'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/')<>1
     or instr(:parquet_uri,'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/')<>1 or not regexp_like(:parquet_uri,'[.]parquet$') then
    raise_application_error(-20004,'Check the regional bucket host and PARQUET_URI');
  end if;
end;
/
-- MinIO 읽기 자격 증명으로 메타데이터 객체를 받아 바이트 수와 스냅샷 ID를 확인한다.
select dbms_lob.getlength(b) bytes, json_value(b,'$."current-snapshot-id"') snapshot_id
from (select dbms_cloud.get_object(credential_name=>'NATIVE_MINIO_CRED',object_uri=>:meta_uri) b from dual);

-- 이 메타데이터 파일이 가리키는 Iceberg 스냅샷 전체를 외부 테이블로 연결한다.
begin
  execute immediate q'~create table XT_ACCESS_ICEBERG
    (ID number(20), ITEM_NAME varchar2(4000 byte), QUANTITY number(20), STATUS varchar2(4000 byte))
    organization external (type oracle_bigdata default directory ICEBERG_LAB_LOG
    access parameters (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
com.oracle.bigdata.access_protocol=iceberg
    ) location (~' || dbms_assert.enquote_literal('iceberg:'||:meta_uri) || '))';
end;
/
create view V_ACCESS_TEST as
select id,item_name,quantity,status from XT_ACCESS_ICEBERG;

-- 이 외부 테이블과 뷰는 지정한 Parquet 객체 한 개를 읽는다.
begin
  execute immediate q'~create table XT_ACCESS_FILE
    (ID number(20), ITEM_NAME varchar2(4000 byte), QUANTITY number(20), STATUS varchar2(4000 byte))
    organization external (type oracle_bigdata default directory ICEBERG_LAB_LOG
    access parameters (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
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
