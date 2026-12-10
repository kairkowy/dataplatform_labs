-- Run as IBG_POC. Args: private Polaris hostname without scheme or port, bucket region.
whenever sqlerror exit sql.sqlcode
set verify off
declare
  n number;
begin
  if sys_context('USERENV','SESSION_USER') <> 'IBG_POC' or sys_context('USERENV','PROXY_USER') is not null then
    raise_application_error(-20003,'Connect directly as IBG_POC');
  end if;
  select count(*) into n from user_mounted_catalogs where catalog_name='ICEBERG_LAB';
  if n=0 then
    dbms_catalog.mount_iceberg(catalog_name=>'ICEBERG_LAB',
      endpoint=>'https://&1/api/catalog/v1/native_catalog',
      catalog_credential=>'POLARIS_OAUTH_CRED',data_storage_credential=>'MINIO_READ_CRED',
      configuration=>sys.json_object_t('{"bucketRegion":"&2","namespaceSeparator":"%1F"}'),
      enabled=>true,catalog_type=>'ICEBERG_POLARIS');
  end if;
end;
/
select catalog_name, catalog_type, is_enabled from user_mounted_catalogs where catalog_name='ICEBERG_LAB';
select owner, table_name from table(dbms_catalog.get_tables('ICEBERG_LAB'));
exit success
