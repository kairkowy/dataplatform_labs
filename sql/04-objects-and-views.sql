-- IBG_POC / ORCLPDB2. 외부 테이블과 뷰를 처음 만들 때 한 번 실행한다.
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
SET DEFINE ON
SET VERIFY OFF
SHOW CON_NAME
-- ACCESS_TEST 샘플데이터 준비에서 출력한 PARQUET_URI 중 하나를 지정한다. 아래는 검증 VM의 파일이다.
COLUMN file_header FORMAT A11
DEFINE access_parquet_uri = 'https://iceberg-native-poc.s3.us-east-1.amazonaws.com/iceberg/NATIVE_POC/ACCESS_TEST/data/00000-0-846f7359-ba93-488c-955a-6ab670163ba0.parquet'

SELECT DBMS_LOB.GETLENGTH(payload) AS file_bytes,
       UTL_RAW.CAST_TO_VARCHAR2(DBMS_LOB.SUBSTR(payload, 4, 1)) AS file_header
FROM (SELECT DBMS_CLOUD.GET_OBJECT(
               credential_name => 'NATIVE_MINIO_CRED',
               object_uri      => '&access_parquet_uri') AS payload
      FROM dual);

-- 이번 스냅샷의 실제 메타데이터 주소를 받아 다음 SELECT와 CREATE TABLE에 사용한다.
DEFINE metadata_uri = MISSING_METADATA
COLUMN metadata_uri NEW_VALUE metadata_uri
SELECT metadata_uri
FROM (
  SELECT JSON_VALUE(metadata, '$.tableDetails.metadataLocationURL') AS metadata_uri
  FROM TABLE(DBMS_CATALOG.GET_TABLES(catalog_name => 'MINIO_NATIVE_ONPREM',
           schema_name => 'NATIVE_POC', table_name => 'ACCESS_TEST', column_flags => 8))
)
WHERE REGEXP_LIKE(metadata_uri,
  '^https://iceberg-native-poc[.]s3[.]us-east-1[.]amazonaws[.]com/iceberg/NATIVE_POC/ACCESS_TEST/metadata/[[:alnum:]_.-]+[.]metadata[.]json$', 'c');

SELECT LENGTH(metadata_blob) AS metadata_bytes,
       JSON_VALUE(metadata_blob, '$."current-snapshot-id"') AS snapshot_id
FROM (SELECT DBMS_CLOUD.GET_OBJECT(
        credential_name => 'NATIVE_MINIO_CRED', object_uri => '&metadata_uri') AS metadata_blob FROM dual);

-- 이 테이블은 위 메타데이터가 가리킨 스냅샷에 고정된다.
CREATE TABLE XT_ACCESS_ICEBERG (
  id NUMBER(20), item_name VARCHAR2(4000 BYTE), quantity NUMBER(20), status VARCHAR2(4000 BYTE)
) ORGANIZATION EXTERNAL (
  TYPE ORACLE_BIGDATA DEFAULT DIRECTORY ICEBERG_LAB_LOG
  ACCESS PARAMETERS (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
com.oracle.bigdata.access_protocol=iceberg
  )
  LOCATION ('iceberg:&metadata_uri')
);
CREATE VIEW V_ACCESS_TEST AS SELECT id, item_name, quantity, status FROM XT_ACCESS_ICEBERG;
UNDEFINE metadata_uri
COLUMN metadata_uri CLEAR

-- 앞에서 읽은 같은 Parquet 파일을 외부 테이블로 연결한다.
CREATE TABLE XT_ACCESS_FILE (
  id NUMBER(20), item_name VARCHAR2(4000 BYTE), quantity NUMBER(20), status VARCHAR2(4000 BYTE)
) ORGANIZATION EXTERNAL (
  TYPE ORACLE_BIGDATA DEFAULT DIRECTORY ICEBERG_LAB_LOG
  ACCESS PARAMETERS (
com.oracle.bigdata.credential.name=NATIVE_MINIO_CRED
com.oracle.bigdata.fileformat=parquet
  )
  LOCATION ('&access_parquet_uri')
);
CREATE VIEW V_ACCESS_FILE AS SELECT id, item_name, quantity, status FROM XT_ACCESS_FILE;
UNDEFINE access_parquet_uri
