"""Upload the five source files and check their MinIO object metadata."""
import hashlib
import os
from pathlib import Path

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

s3 = boto3.client(
    "s3", endpoint_url="https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com",
    region_name="us-east-1", verify=os.environ["ICEBERG_CA_FILE"],
    config=Config(signature_version="s3v4", s3={"addressing_style": "path"}, proxies={}),
)
bucket = "iceberg-native-poc"
for name in ("orders_01.csv", "orders_02.csv", "orders_03.csv",
             "orders_04.parquet", "orders_05.parquet"):
    source = Path("source/30-orders") / name
    key = "iceberg/incoming/file-inventory/30-orders/" + name
    body = source.read_bytes()
    digest = hashlib.sha256(body).hexdigest()
    # 기존 객체는 HEAD로 확인한다. 새 키만 조건부 업로드한다.
    try:
        head = s3.head_object(Bucket=bucket, Key=key)
    except ClientError as error:
        if error.response["ResponseMetadata"]["HTTPStatusCode"] != 404:
            raise
        try:
            s3.put_object(
                Bucket=bucket, Key=key, Body=body, IfNoneMatch="*",
                Metadata={"sha256": digest},
                ContentType="text/csv" if name.endswith(".csv") else "application/octet-stream",
            )
        except ClientError as conflict:
            if conflict.response["ResponseMetadata"]["HTTPStatusCode"] != 412:
                raise
        head = s3.head_object(Bucket=bucket, Key=key)
    if head["ContentLength"] != len(body) or head["Metadata"].get("sha256") != digest:
        raise ValueError(f"Different content at {key}")
    print(key, head["ContentLength"])
