-- ORCLPDB2에 IBG_POC로 직접 접속한다. 마운트가 이미 있으면 기존 설정을 사용한다.
whenever sqlerror exit sql.sqlcode
set verify off
declare
  n number;
begin
  if sys_context('USERENV','SESSION_USER') <> 'IBG_POC' or sys_context('USERENV','PROXY_USER') is not null
     or sys_context('USERENV','CON_NAME') <> 'ORCLPDB2' then
    raise_application_error(-20003,'Connect directly as IBG_POC');
  end if;
  select count(*) into n from user_mounted_catalogs where catalog_name='MINIO_NATIVE_ONPREM';
  if n=0 then
    -- catalog_credential은 Polaris OAuth 토큰용이고 data_storage_credential은 MinIO S3 서명용이다.
    dbms_catalog.mount_iceberg(catalog_name=>'MINIO_NATIVE_ONPREM',
      endpoint=>'https://polaris-443.native-iceberg.test/api/catalog/v1/native_catalog',
      catalog_credential=>'NATIVE_POLARIS_SERVICE_CRED',data_storage_credential=>'NATIVE_MINIO_CRED',
      configuration=>sys.json_object_t('{"bucketRegion":"us-east-1","namespaceSeparator":"%1F"}'),
      enabled=>true,catalog_type=>'ICEBERG_POLARIS');
  end if;
end;
/
select catalog_name, catalog_type, is_enabled from user_mounted_catalogs where catalog_name='MINIO_NATIVE_ONPREM';
select owner, table_name from table(dbms_catalog.get_tables('MINIO_NATIVE_ONPREM'));
exit success
