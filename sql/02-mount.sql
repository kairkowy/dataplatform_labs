-- ORCLPDB2에 직접 로그인한 IBG_POC에서 실행한다.
SHOW USER
SHOW CON_NAME
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
DECLARE
  n NUMBER;
BEGIN
  IF SYS_CONTEXT('USERENV','SESSION_USER') <> 'IBG_POC'
     OR SYS_CONTEXT('USERENV','CON_NAME') <> 'ORCLPDB2'
     OR SYS_CONTEXT('USERENV','PROXY_USER') IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20003,'Connect directly as IBG_POC in ORCLPDB2');
  END IF;
  SELECT COUNT(*) INTO n FROM user_mounted_catalogs WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
  IF n = 0 THEN
    -- Polaris에는 Bearer 토큰을, MinIO에는 S3 서명 키를 사용한다.
    DBMS_CATALOG.MOUNT_ICEBERG(
      catalog_name            => 'MINIO_NATIVE_ONPREM',
      endpoint                => 'https://polaris-443.native-iceberg.test/api/catalog/v1/native_catalog',
      catalog_credential      => 'NATIVE_POLARIS_SERVICE_CRED',
      data_storage_credential => 'NATIVE_MINIO_CRED',
      configuration           => SYS.JSON_OBJECT_T('{"bucketRegion":"us-east-1","namespaceSeparator":"%1F"}'),
      enabled                 => TRUE,
      catalog_type            => 'ICEBERG_POLARIS');
  END IF;
END;
/
SET LINESIZE 120 TAB OFF
COLUMN catalog_name FORMAT A19
COLUMN catalog_type FORMAT A12
COLUMN is_enabled FORMAT A9
SELECT catalog_name, catalog_type, is_enabled FROM user_mounted_catalogs WHERE catalog_name = 'MINIO_NATIVE_ONPREM';
COLUMN owner FORMAT A30
COLUMN table_name FORMAT A50
SELECT owner, table_name FROM TABLE(DBMS_CATALOG.GET_TABLES('MINIO_NATIVE_ONPREM'));

-- 마운트된 REST 카탈로그에서 Polaris 네임스페이스의 테이블 목록을 직접 읽는다.
COLUMN owner FORMAT A14
COLUMN table_name FORMAT A18
SELECT owner, table_name
FROM all_tables@MINIO_NATIVE_ONPREM
WHERE owner = 'NATIVE_POC'
ORDER BY table_name;
