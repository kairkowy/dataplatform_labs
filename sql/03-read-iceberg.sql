-- IBG_POC / ORCLPDB2에서 ACCESS_TEST의 행과 스냅샷을 조회한다.
SHOW CON_NAME
SET LINESIZE 200 PAGESIZE 100
-- ACCESS_TEST를 등록한 뒤 현재 스냅샷의 장비 데이터를 직접 읽는다.
COLUMN item_name FORMAT A20
COLUMN status FORMAT A8
SELECT *
FROM NATIVE_POC.ACCESS_TEST@MINIO_NATIVE_ONPREM
ORDER BY id;

COLUMN snapshot_id FORMAT A22
COLUMN metadata_uri FORMAT A155
SELECT JSON_VALUE(metadata, '$.tableDetails.metadataDetails.metadata."current-snapshot-id"') AS snapshot_id,
       JSON_VALUE(metadata, '$.tableDetails.metadataLocationURL') AS metadata_uri
FROM TABLE(DBMS_CATALOG.GET_TABLES(catalog_name => 'MINIO_NATIVE_ONPREM',
           schema_name => 'NATIVE_POC', table_name => 'ACCESS_TEST', column_flags => 8));

-- 이 실습 테이블에서 GENERATE_TABLE_SELECT가 반환한 외부 테이블 정의로 실제 행을 읽는다.
-- LOCATION ('iceberg:')는 조회 시점의 Polaris 테이블을 사용한다.
SELECT t.id, t.item_name, t.quantity, t.status
FROM EXTERNAL (
("ID" NUMBER(20),"ITEM_NAME" VARCHAR2(4000 BYTE),"QUANTITY" NUMBER(20),"STATUS" VARCHAR2(4000 BYTE))
  TYPE ORACLE_BIGDATA
  ACCESS PARAMETERS
  (
com.oracle.bigdata.credential.schema="IBG_POC"
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.access_protocol=iceberg
com.oracle.bigdata.access_protocol.config='{"iceberg_catalog_type":"polaris","rest_catalog_endpoint":"https://polaris-443.native-iceberg.test/api/catalog","rest_catalog_prefix":"native_catalog","table_path":["NATIVE_POC","ACCESS_TEST"],"rest_authentication":{"rest_auth_cred":"NATIVE_POLARIS_SERVICE_CRED"}}'
com.oracle.bigdata.fileformat=parquet
  )
  LOCATION ('iceberg:')
  REJECT LIMIT UNLIMITED) t
ORDER BY t.id;
