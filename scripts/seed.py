"""Create the lab catalog/namespace and commit one five-row Iceberg v2 snapshot."""
import getpass
import os
import argparse

import pyarrow as pa
from pyarrow import fs
import requests
from pyiceberg.catalog import load_catalog

host = os.environ["POLARIS_HOST"]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--register", metavar="METADATA_S3_URI", help="Re-register a known committed snapshot after a PoC catalog restart")
args = parser.parse_args()
bucket = os.environ["BUCKET"]
region = os.environ["REGION"]
ca = os.environ["CA_FILE"]
base = f"https://{host}"
storage = f"https://{os.environ['MINIO_HOST']}"
admin = "lab-admin"
password = getpass.getpass("Polaris lab-admin OAuth secret: ")
writer_key = getpass.getpass("MinIO lake-writer password: ")
session = requests.Session()
session.trust_env = False
session.verify = ca
token = session.post(base + "/api/catalog/v1/oauth/tokens", auth=(admin, password),
                     data={"grant_type":"client_credentials","scope":"PRINCIPAL_ROLE:ALL"}, timeout=15)
token.raise_for_status()
session.headers.update({"Authorization":"Bearer " + token.json()["access_token"], "Polaris-Realm":"POLARIS"})
catalog_url = base + "/api/management/v1/catalogs"
spec = {"name":"native_catalog", "type":"INTERNAL", "readOnly":False,
        "properties":{"default-base-location":f"s3://{bucket}/iceberg"},
        "storageConfigInfo":{"storageType":"S3","allowedLocations":[f"s3://{bucket}/iceberg"],
                             "endpointInternal":storage,"pathStyleAccess":True,"region":region}}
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
           "credential":f"{admin}:{password}", "scope":"PRINCIPAL_ROLE:ALL",
           "oauth2-server-uri":base + "/api/catalog/v1/oauth/tokens",
           "header.Polaris-Realm":"POLARIS", "header.X-Iceberg-Access-Delegation":"",
           "ssl.cabundle":ca, "s3.endpoint":storage, "s3.region":region,
           "s3.access-key-id":"lake-writer", "s3.secret-access-key":writer_key,
           "s3.force-virtual-addressing":"false",
           "py-io-impl":"pyiceberg.io.pyarrow.PyArrowFileIO"}
catalog = load_catalog("lake", **options)
catalog.create_namespace_if_not_exists("NATIVE_POC")
name = ("NATIVE_POC", "ACCESS_TEST")
schema = pa.schema([("ID", pa.int64()), ("ITEM_NAME", pa.string()),
                    ("QUANTITY", pa.int64()), ("STATUS", pa.string())])
data = pa.Table.from_arrays([[1,2,3,4,5], ["ENGINE","SENSOR","RADAR","ANTENNA","CONTROL_UNIT"],
                             [100,200,300,400,500], ["PASS","PASS","FAIL","PASS","FAIL"]], schema=schema)
location = f"s3://{bucket}/iceberg/NATIVE_POC/ACCESS_TEST"
if catalog.table_exists(name):
    table = catalog.load_table(name)
elif args.register:
    if not args.register.startswith(location + "/metadata/") or not args.register.endswith(".metadata.json"):
        raise ValueError("Supply the committed metadata URI under this lab table's metadata prefix")
    table = catalog.register_table(name, args.register)
else:
    s3 = fs.S3FileSystem(access_key="lake-writer", secret_key=writer_key, region=region,
                         scheme="https", endpoint_override=os.environ["MINIO_HOST"], tls_ca_file_path=ca)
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
    key = task.file.file_path.removeprefix(f"s3://{bucket}/")
    print("PARQUET_URI", f"https://{bucket}.s3.{region}.amazonaws.com/{key}")
