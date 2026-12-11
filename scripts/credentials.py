"""Run as the lab schema in its PDB; credentials are passed to PL/SQL as binds."""
import getpass
import oracledb

with oracledb.connect(user="IBG_POC", password=getpass.getpass("IBG_POC password: "), dsn="127.0.0.1:1521/orclpdb2.subnet0lab23ai.labswoko.oraclevcn.com") as db:
    with db.cursor() as c:
        c.execute("select sys_context('USERENV','SESSION_USER'),sys_context('USERENV','CON_NAME') from dual")
        if c.fetchone() != ("IBG_POC", "ORCLPDB2"):
            raise RuntimeError("Unexpected schema or PDB")
        c.execute("select credential_name from user_credentials")
        existing = {r[0] for r in c}
        # db-26-2의 principal 발급 결과 JSON에서 .credentials.clientId와 .credentials.clientSecret을 입력한다.
        # /home/oracle/polaris-reader.<생성된 접미사>/oracle_iceberg_reader.json
        if "NATIVE_POLARIS_SERVICE_CRED" not in existing:
            c.execute("""begin dbms_share.create_bearer_token_credential(
              credential_name=>'NATIVE_POLARIS_SERVICE_CRED',token_endpoint=>'https://polaris-443.native-iceberg.test/api/catalog/v1/oauth/tokens',
              client_id=>:client_id,client_secret=>:secret,token_scope=>'PRINCIPAL_ROLE:ALL',
              token_refresh_rate=>59,grant_type=>'client_credentials'); end;""",
              client_id=getpass.getpass("Polaris OAuth client ID: "),
              secret=getpass.getpass("Polaris OAuth client secret: "))
        # ai-platform의 /home/opc/native-iceberg-poc/config/s3-test.env에서 TEST_ACCESS_KEY, TEST_SECRET_KEY를 입력한다.
        if "NATIVE_MINIO_CRED" not in existing:
            c.execute("""begin dbms_cloud.create_credential(credential_name=>'NATIVE_MINIO_CRED',
              username=>:access_id,password=>:secret); end;""", access_id=getpass.getpass("MinIO read access key ID: "),
              secret=getpass.getpass("MinIO read secret key: "))
        c.execute("select credential_name,enabled from user_credentials where credential_name in ('NATIVE_POLARIS_SERVICE_CRED','NATIVE_MINIO_CRED')")
        print(c.fetchall())
