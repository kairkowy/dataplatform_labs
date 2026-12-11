-- ORCLPDB2의 IBG_POC 전용. 신규 구성에서 @sql/credentials.sql로 실행한다.
SET ECHO OFF
SET VERIFY OFF
SET HISTORY OFF
SET DEFINE ON
SPOOL OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
-- db-26-2의 principal 발급 결과 JSON에서 .credentials.clientId와 .credentials.clientSecret을 입력한다.
-- 발급 파일 경로는 /home/oracle/polaris-reader.<생성된 접미사>/oracle_iceberg_reader.json 형식이다.
ACCEPT polaris_id CHAR PROMPT 'Polaris OAuth client ID: ' HIDE
ACCEPT polaris_secret CHAR PROMPT 'Polaris OAuth client secret: ' HIDE
-- ai-platform의 /home/opc/native-iceberg-poc/config/s3-test.env에서 TEST_ACCESS_KEY와 TEST_SECRET_KEY를 입력한다.
ACCEPT minio_id CHAR PROMPT 'MinIO read access key ID: ' HIDE
ACCEPT minio_secret CHAR PROMPT 'MinIO read secret key: ' HIDE

DECLARE
  n NUMBER;
BEGIN
  IF SYS_CONTEXT('USERENV','SESSION_USER') <> 'IBG_POC'
     OR SYS_CONTEXT('USERENV','CON_NAME') <> 'ORCLPDB2'
     OR SYS_CONTEXT('USERENV','PROXY_USER') IS NOT NULL THEN
    RAISE_APPLICATION_ERROR(-20003,'Connect directly as IBG_POC in ORCLPDB2');
  END IF;
  -- 카탈로그 인증에는 Polaris의 OAuth 클라이언트를 등록한다.
  SELECT COUNT(*) INTO n FROM user_credentials WHERE credential_name = 'NATIVE_POLARIS_SERVICE_CRED';
  IF n = 0 THEN
    DBMS_SHARE.CREATE_BEARER_TOKEN_CREDENTIAL(
      credential_name => 'NATIVE_POLARIS_SERVICE_CRED',
      token_endpoint  => 'https://polaris-443.native-iceberg.test/api/catalog/v1/oauth/tokens',
      client_id       => q'~&polaris_id~',
      client_secret   => q'~&polaris_secret~',
      token_scope     => 'PRINCIPAL_ROLE:ALL',
      token_refresh_rate => 59,
      grant_type      => 'client_credentials');
  END IF;
  -- 객체 읽기에는 MinIO의 읽기 전용 S3 키를 등록한다.
  SELECT COUNT(*) INTO n FROM user_credentials WHERE credential_name = 'NATIVE_MINIO_CRED';
  IF n = 0 THEN
    DBMS_CLOUD.CREATE_CREDENTIAL(
      credential_name => 'NATIVE_MINIO_CRED',
      username        => q'~&minio_id~',
      password        => q'~&minio_secret~');
  END IF;
END;
/
UNDEFINE polaris_id polaris_secret minio_id minio_secret
CLEAR BUFFER
SELECT credential_name, enabled FROM user_credentials
WHERE credential_name IN ('NATIVE_POLARIS_SERVICE_CRED', 'NATIVE_MINIO_CRED');
