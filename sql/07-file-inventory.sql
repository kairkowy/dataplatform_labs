-- IBG_POC / ORCLPDB2. 파일 목록은 로컬 뷰 생성 전부터 직접 조회할 수 있다.
SET LINESIZE 360 PAGESIZE 100 TAB OFF FEEDBACK OFF
COLUMN file_name FORMAT A17
COLUMN file_format FORMAT A11
COLUMN object_key FORMAT A60
COLUMN size_bytes FORMAT 9999999999
COLUMN uploaded_at_utc FORMAT A20
COLUMN object_uri FORMAT A115
COLUMN sha256 FORMAT A64
SELECT *
FROM NATIVE_POC.FILE_INVENTORY@MINIO_NATIVE_ONPREM
ORDER BY file_name;

-- IBG_POC / ORCLPDB2에서 처음 한 번 실행한다.
DECLARE
  inventory_select CLOB;
BEGIN
  inventory_select := DBMS_CATALOG.GENERATE_TABLE_SELECT(
    catalog_name => 'MINIO_NATIVE_ONPREM',
    schema_name  => 'NATIVE_POC',
    table_name   => 'FILE_INVENTORY');
  EXECUTE IMMEDIATE 'CREATE VIEW V_FILE_INVENTORY AS ' || inventory_select;
END;
/

-- 이전 샘플로 XT_INVENTORY_CSV를 이미 만든 경우에는 CREATE_EXTERNAL_TABLE 블록 대신 아래 LOCATION 변경문을 실행한다.
-- ALTER TABLE XT_INVENTORY_CSV LOCATION ('https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/incoming/file-inventory/30-orders/orders_01.csv');

-- 목록에서 선택한 CSV의 실제 HTTPS URI를 사용해 외부 테이블을 한 번 생성한다.
DECLARE
  csv_uri VARCHAR2(4000);
BEGIN
  SELECT object_uri INTO csv_uri
  FROM v_file_inventory
  WHERE file_name = 'orders_01.csv' AND file_format = 'CSV'
    AND object_uri = 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/' || object_key
    AND object_key = 'iceberg/incoming/file-inventory/30-orders/' || file_name;

  DBMS_CLOUD.CREATE_EXTERNAL_TABLE(
    table_name      => 'XT_INVENTORY_CSV',
    credential_name => 'NATIVE_MINIO_CRED',
    file_uri_list   => csv_uri,
    column_list     => 'ORDER_ID NUMBER, PRODUCT VARCHAR2(40), QUANTITY NUMBER',
    format          => JSON_OBJECT('type' VALUE 'csv', 'skipheaders' VALUE 1,
                                   'delimiter' VALUE ',', 'logdir' VALUE 'ICEBERG_LAB_LOG'));
END;
/

set tab off feedback off linesize 150 pagesize 100
column file_name format a18
column file_format format a11
column uploaded_at_utc format a20
column product format a12
select file_name, file_format, size_bytes, uploaded_at_utc from v_file_inventory order by file_name;
select file_format, count(*) as file_count, sum(size_bytes) as total_bytes from v_file_inventory group by file_format order by file_format;
COLUMN csv_text FORMAT A70
SELECT UTL_RAW.CAST_TO_VARCHAR2(DBMS_LOB.SUBSTR(
         DBMS_CLOUD.GET_OBJECT('NATIVE_MINIO_CRED', object_uri), 2000, 1)) AS csv_text
FROM v_file_inventory
WHERE file_name = 'orders_01.csv' AND file_format = 'CSV';

select order_id, product, quantity from xt_inventory_csv order by order_id;
select count(*) as order_count, sum(quantity) as total_quantity from xt_inventory_csv;
