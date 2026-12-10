#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
local_ip "$MINIO_IP"
export MC_CONFIG_DIR=/root/.mc-iceberg-lab
install -d -m 0700 "$MC_CONFIG_DIR/certs/CAs"
install -m 0644 "$CA_FILE" "$MC_CONFIG_DIR/certs/CAs/lab.pem"
# The admin endpoint can be reached locally by its TLS name (private resolver).
source /etc/iceberg-lab/minio.env
umask 077
printf '%s\n%s\n' "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" |
    mc alias set lake "https://$MINIO_HOST" --api S3v4 --path on >/dev/null
mc mb --ignore-existing --region "$REGION" "lake/$BUCKET"
work=$(mktemp -d)
trap 'rm -f "$work/reader.json" "$work/writer.json"; rmdir "$work"' EXIT
for role in reader writer; do
    actions='"s3:GetObject"'
    if [[ $role == writer ]]; then
        actions+=',"s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"'
    fi
    cat > "$work/$role.json" <<EOF
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetBucketLocation","s3:ListBucket"],"Resource":["arn:aws:s3:::$BUCKET"]},
 {"Effect":"Allow","Action":[$actions],"Resource":["arn:aws:s3:::$BUCKET/iceberg/*"]}
]}
EOF
    mc admin policy create lake "iceberg-$role" "$work/$role.json"
    if ! mc admin user info lake "lake-$role" >/dev/null 2>&1; then
        pw=$(secret "New lake-$role password")
        printf '%s\n%s\n' "lake-$role" "$pw" | mc admin user add lake >/dev/null
        unset pw
    fi
    mc admin policy attach lake "iceberg-$role" --user "lake-$role"
done
