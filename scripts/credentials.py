"""Run as the lab schema in its PDB; credentials are passed to PL/SQL as binds."""
import getpass
import os
import oracledb

host = os.environ["POLARIS_HOST"]
dsn = f"{os.environ['DB_HOST']}:{os.environ['DB_PORT']}/{os.environ['DB_SERVICE']}"
with oracledb.connect(user="IBG_POC", password=getpass.getpass("IBG_POC password: "), dsn=dsn) as db:
    with db.cursor() as c:
        c.execute("select sys_context('USERENV','SESSION_USER'),sys_context('USERENV','CON_NAME') from dual")
        if c.fetchone() != ("IBG_POC", os.environ["PDB"].upper()):
            raise RuntimeError("Unexpected schema or PDB")
        c.execute("select credential_name from user_credentials")
        existing = {r[0] for r in c}
        if "POLARIS_OAUTH_CRED" not in existing:
            c.execute("""begin dbms_share.create_bearer_token_credential(
              credential_name=>'POLARIS_OAUTH_CRED',token_endpoint=>:endpoint,
              client_id=>:id,client_secret=>:secret,token_scope=>'PRINCIPAL_ROLE:ALL',
              token_refresh_rate=>59,grant_type=>'client_credentials'); end;""",
              endpoint=f"https://{host}/api/catalog/v1/oauth/tokens",
              id=input("Polaris client ID [lab-admin]: ").strip() or "lab-admin",
              secret=getpass.getpass("Polaris OAuth secret: "))
        if "MINIO_READ_CRED" not in existing:
            c.execute("""begin dbms_cloud.create_credential(credential_name=>'MINIO_READ_CRED',
              username=>'lake-reader',password=>:secret); end;""", secret=getpass.getpass("MinIO lake-reader password: "))
        c.execute("select credential_name,enabled from user_credentials where credential_name in ('POLARIS_OAUTH_CRED','MINIO_READ_CRED')")
        print(c.fetchall())
