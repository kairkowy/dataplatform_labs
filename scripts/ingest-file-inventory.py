"""Commit MinIO source object metadata to the Iceberg REST catalog."""
import fcntl
import os
import re
from datetime import timezone
from urllib.parse import quote

import boto3
import pyarrow as pa
import requests
from botocore.config import Config
from botocore.exceptions import ClientError
from pyiceberg.catalog import load_catalog
from pyiceberg.expressions import In

bucket = "iceberg-native-poc"
source_root = "iceberg/incoming/file-inventory/"
prefix = source_root + "30-orders/"
endpoint = "https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com"
base = "https://polaris-443.native-iceberg.test"
ca = os.environ["ICEBERG_CA_FILE"]
location = "s3://iceberg-native-poc/iceberg/NATIVE_POC/FILE_INVENTORY"
pointer_key = "iceberg/file-inventory-control/committed-metadata.txt"
name = ("NATIVE_POC", "FILE_INVENTORY")
schema = pa.schema([("FILE_NAME", pa.string()), ("FILE_FORMAT", pa.string()),
                    ("OBJECT_KEY", pa.string()), ("SIZE_BYTES", pa.int64()),
                    ("UPLOADED_AT_UTC", pa.string()), ("OBJECT_URI", pa.string()),
                    ("SHA256", pa.string())])

def optional(get, **params):
    try:
        return get(Bucket=bucket, **params)
    except ClientError as error:
        if error.response["Error"]["Code"] in ("404", "NoSuchKey", "NotFound"):
            return None
        raise

def load_inventory():
    client_id = os.environ["POLARIS_CLIENT_ID"]
    secret = os.environ["POLARIS_CLIENT_SECRET"]
    rest = requests.Session()
    rest.trust_env = False
    rest.verify = ca
    token = rest.post(base + "/api/catalog/v1/oauth/tokens", auth=(client_id, secret),
                      data={"grant_type":"client_credentials","scope":"PRINCIPAL_ROLE:ALL"}, timeout=15)
    token.raise_for_status()
    rest.headers.update({"Authorization":"Bearer " + token.json()["access_token"], "Polaris-Realm":"POLARIS"})
    api = base + "/api/management/v1/catalogs"
    result = rest.get(api + "/native_catalog", timeout=15)
    if result.status_code == 404:
        # 신규 구축 시 같은 MinIO 창고를 사용하는 카탈로그를 등록한다.
        spec = {"name":"native_catalog","type":"INTERNAL","readOnly":False,
                "properties":{"default-base-location":"s3://iceberg-native-poc/iceberg"},
                "storageConfigInfo":{"storageType":"S3","allowedLocations":["s3://iceberg-native-poc"],
                                     "endpointInternal":endpoint,"pathStyleAccess":True,"region":"us-east-1"}}
        rest.post(api, json={"catalog":spec}, timeout=30).raise_for_status()
    else:
        result.raise_for_status()
        spec = result.json()
        spec = spec.get("catalog", spec)
        if (spec["storageConfigInfo"].get("endpointInternal") != endpoint
                or spec["properties"].get("default-base-location") != "s3://iceberg-native-poc/iceberg"):
            raise RuntimeError("Unexpected native_catalog storage endpoint")
    cat = load_catalog("lake", **{
        "type":"rest","uri":base+"/api/catalog","warehouse":"native_catalog",
        "credential":client_id+":"+secret,"scope":"PRINCIPAL_ROLE:ALL",
        "oauth2-server-uri":base+"/api/catalog/v1/oauth/tokens","ssl.cabundle":ca,
        "header.Polaris-Realm":"POLARIS","header.X-Iceberg-Access-Delegation":"",
        "s3.endpoint":endpoint,"s3.region":"us-east-1","s3.force-virtual-addressing":"false",
        "s3.access-key-id":os.environ["AWS_ACCESS_KEY_ID"],
        "s3.secret-access-key":os.environ["AWS_SECRET_ACCESS_KEY"],
        "py-io-impl":"pyiceberg.io.pyarrow.PyArrowFileIO"})
    cat.create_namespace_if_not_exists(name[0])
    if cat.table_exists(name):
        table = cat.load_table(name)
    else:
        saved = optional(s3.get_object, Key=pointer_key)
        if saved:
            uri = saved["Body"].read().decode().strip()
            if not uri.startswith(location+"/metadata/") or not uri.endswith(".metadata.json"):
                raise ValueError("Unexpected recovery metadata URI")
            table = cat.register_table(name, uri)
        else:
            files = s3.list_objects_v2(Bucket=bucket, Prefix=location.split(bucket+"/",1)[1]+"/", MaxKeys=1)
            if files["KeyCount"]:
                raise RuntimeError("Existing warehouse files: recover the last committed pointer first")
            # 원천을 복사하지 않고 파일 목록용 Iceberg 테이블을 등록한다.
            table = cat.create_table(name, schema=schema, location=location, properties={"format-version":"2"})
    if table.location().rstrip("/") != location or table.schema().as_arrow().names != schema.names:
        raise RuntimeError("Unexpected FILE_INVENTORY location or schema")
    return table

def read_source(key):
    file_name = key[len(prefix):]
    head = s3.head_object(Bucket=bucket, Key=key)
    digest = head["Metadata"].get("sha256", "")
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise ValueError(f"Missing source checksum: {key}")
    return {
        "FILE_NAME": file_name,
        "FILE_FORMAT": file_name.rsplit(".", 1)[1].upper(),
        "OBJECT_KEY": key,
        "SIZE_BYTES": head["ContentLength"],
        "UPLOADED_AT_UTC": head["LastModified"].astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "OBJECT_URI": "https://iceberg-native-poc.s3.us-east-1.amazonaws.com/" + quote(key),
        "SHA256": digest,
    }

s3 = boto3.client("s3", endpoint_url=endpoint, region_name="us-east-1", verify=ca,
                  config=Config(signature_version="s3v4",s3={"addressing_style":"path"},proxies={}))
with open(".file-inventory.lock","a") as lock:
    # 이 VM의 적재를 직렬화하고 같은 객체 키는 한 번만 커밋한다.
    fcntl.flock(lock, fcntl.LOCK_EX)
    # 전용 원천 경로를 열거한다. Iceberg 자체의 data/와 metadata/는 다른 경로에 있다.
    pages = s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix)
    keys = sorted(obj["Key"] for page in pages for obj in page.get("Contents", [])
                  if re.fullmatch(r"[A-Za-z0-9_-]+\.(csv|parquet)", obj["Key"][len(prefix):]))
    if not keys:
        raise SystemExit("No source objects")
    table = load_inventory()
    prior = table.scan().to_arrow().to_pylist()
    known = {r["OBJECT_KEY"]:r for r in prior}
    if len(known) != len(prior):
        raise RuntimeError("Duplicate object keys in inventory")
    added = []
    previous_sample_keys = []
    for key in keys:
        row = read_source(key)
        old = known.get(row["OBJECT_KEY"])
        if old is None:
            added.append(row)
            # 구판의 같은 샘플만 다음 스냅샷에서 교체한다. 이전 객체와 스냅샷은 보존된다.
            name_in_batch = row["FILE_NAME"]
            previous_key = source_root + name_in_batch
            if previous_key in known and re.fullmatch(r"orders_(?:0[1-3][.]csv|0[45][.]parquet)", name_in_batch):
                previous_sample_keys.append(previous_key)
        elif old != row:
            raise RuntimeError(f"Catalog row differs: {key}")
    if added:
        batch = pa.Table.from_pylist(added, schema=schema)
        if previous_sample_keys:
            table.overwrite(batch, overwrite_filter=In("OBJECT_KEY", previous_sample_keys))
        else:
            table.append(batch)
    table.refresh()
    # 성공한 커밋의 메타데이터 위치만 보관한다. 재실행 시 최신 포인터를 보완한다.
    uri = table.metadata_location
    saved = optional(s3.get_object, Key=pointer_key)
    if not saved or saved["Body"].read().decode().strip() != uri:
        s3.put_object(Bucket=bucket, Key=pointer_key, Body=(uri+"\n").encode())
    print("SOURCES", len(keys), "WRITTEN_ROWS", len(added), "INVENTORY_ROWS", table.scan().count())
    print("SNAPSHOT", table.current_snapshot().snapshot_id)
    print("METADATA", uri)
