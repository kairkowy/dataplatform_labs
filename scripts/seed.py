"""Create the lab catalog/namespace and commit one five-row Iceberg v2 snapshot."""
import getpass
import argparse

import pyarrow as pa
from pyarrow import fs
import requests
from pyiceberg.catalog import load_catalog

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--register", metavar="METADATA_S3_URI", help="Re-register a known committed snapshot after a PoC catalog restart")
args = parser.parse_args()
ca = "/etc/polaris/certs/ca.crt"
base = "https://polaris-443.native-iceberg.test"
storage = "https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com"
# Polaris 관리자 ID와 secret은 aiagent의 /etc/polaris/bootstrap/polaris-auth.env에서 확인한다.
# 입력 순서는 POLARIS_ROOT_CLIENT_ID, POLARIS_ROOT_CLIENT_SECRET이다.
client_id = getpass.getpass("Polaris OAuth client ID: ")
password = getpass.getpass("Polaris OAuth client secret: ")
# MinIO Writer ID와 secret은 ai-platform의 /home/opc/native-iceberg-poc/config/polaris-s3.env에서 확인한다.
# 입력 순서는 POLARIS_S3_ACCESS_KEY, POLARIS_S3_SECRET_KEY이다.
writer_id = getpass.getpass("MinIO writer access key ID: ")
writer_key = getpass.getpass("MinIO writer secret key: ")
session = requests.Session()
session.trust_env = False
session.verify = ca
token = session.post(base + "/api/catalog/v1/oauth/tokens", auth=(client_id, password),
                     data={"grant_type":"client_credentials","scope":"PRINCIPAL_ROLE:ALL"}, timeout=15)
token.raise_for_status()
session.headers.update({"Authorization":"Bearer " + token.json()["access_token"], "Polaris-Realm":"POLARIS"})
catalog_url = base + "/api/management/v1/catalogs"
spec = {"name":"native_catalog", "type":"INTERNAL", "readOnly":False,
        "properties":{"default-base-location":"s3://iceberg-native-poc/iceberg"},
        "storageConfigInfo":{"storageType":"S3","allowedLocations":["s3://iceberg-native-poc"],
                             "endpointInternal":storage,"pathStyleAccess":True,"region":"us-east-1"}}
current = session.get(catalog_url + "/native_catalog", timeout=15)
if current.status_code == 404:
    created = session.post(catalog_url, json={"catalog":spec}, timeout=20)
    created.raise_for_status()
else:
    current.raise_for_status()
    existing = current.json()
    existing = existing.get("catalog", existing)
    assert existing["properties"]["default-base-location"] == spec["properties"]["default-base-location"]
    assert existing["storageConfigInfo"]["endpointInternal"] == storage

options = {"type":"rest", "uri":base + "/api/catalog", "warehouse":"native_catalog",
           "credential":f"{client_id}:{password}", "scope":"PRINCIPAL_ROLE:ALL",
           "oauth2-server-uri":base + "/api/catalog/v1/oauth/tokens",
           "header.Polaris-Realm":"POLARIS", "header.X-Iceberg-Access-Delegation":"",
           "ssl.cabundle":ca, "s3.endpoint":storage, "s3.region":"us-east-1",
           "s3.access-key-id":writer_id, "s3.secret-access-key":writer_key,
           "s3.force-virtual-addressing":"false",
           "py-io-impl":"pyiceberg.io.pyarrow.PyArrowFileIO"}
catalog = load_catalog("lake", **options)
catalog.create_namespace_if_not_exists("NATIVE_POC")
name = ("NATIVE_POC", "ACCESS_TEST")
schema = pa.schema([("ID", pa.int64()), ("ITEM_NAME", pa.string()),
                    ("QUANTITY", pa.int64()), ("STATUS", pa.string())])
data = pa.Table.from_arrays([[1,2,3,4,5], ["ENGINE","SENSOR","RADAR","ANTENNA","CONTROL_UNIT"],
                             [100,200,300,400,500], ["PASS","PASS","FAIL","PASS","FAIL"]], schema=schema)
location = "s3://iceberg-native-poc/iceberg/NATIVE_POC/ACCESS_TEST"
if catalog.table_exists(name):
    table = catalog.load_table(name)
elif args.register:
    if not args.register.startswith(location + "/metadata/") or not args.register.endswith(".metadata.json"):
        raise ValueError("Supply the committed metadata URI under this lab table's metadata prefix")
    table = catalog.register_table(name, args.register)
else:
    s3 = fs.S3FileSystem(access_key=writer_id, secret_key=writer_key, region="us-east-1",
                         scheme="https", endpoint_override="ai-platform.subnet0lab23ai.labswoko.oraclevcn.com", tls_ca_file_path=ca)
    prefix = location.removeprefix("s3://")
    if s3.get_file_info(fs.FileSelector(prefix, allow_not_found=True)):
        raise RuntimeError("Storage already has files. Use --register with the known committed metadata URI.")
    table = catalog.create_table(name, schema=schema, location=location,
                                 properties={"format-version":"2","write.parquet.compression-codec":"snappy"})
if table.location().rstrip("/") != location:
    raise RuntimeError("Existing table uses a different location.")
if table.current_snapshot() is None:
    table.append(data)
table.refresh()
if table.scan().to_arrow().sort_by("ID").to_pylist() != data.to_pylist():
    raise RuntimeError("Existing snapshot differs from the fixture; no rows were appended to it.")
print("SNAPSHOT", table.current_snapshot().snapshot_id)
print("METADATA", table.metadata_location)
for task in table.scan().plan_files():
    key = task.file.file_path.removeprefix("s3://iceberg-native-poc/")
    print("PARQUET_URI", f"https://iceberg-native-poc.s3.us-east-1.amazonaws.com/{key}")
