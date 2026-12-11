#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"
need_root
local_ip "10.0.163.202"
export MC_CONFIG_DIR=/root/.mc-iceberg-lab
install -d -m 0700 "$MC_CONFIG_DIR/certs/CAs"
install -m 0644 "/home/opc/native-iceberg-poc/certs/native-poc-ca.crt" "$MC_CONFIG_DIR/certs/CAs/lab.pem"
# mc는 내부 CA와 MinIO의 TLS 호스트명을 사용한다. 관리자 키는 권한이 제한된 로컬 파일에서 읽는다.
source /etc/minio/minio.env
umask 077
printf '%s\n%s\n' "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" |
    mc alias set native-poc "https://ai-platform.subnet0lab23ai.labswoko.oraclevcn.com" --api S3v4 --path on >/dev/null
mc mb --ignore-existing --region "us-east-1" "native-poc/iceberg-native-poc"
work=$(mktemp -d)
trap 'rm -f "$work/reader.json" "$work/writer.json"; rmdir "$work"' EXIT
# Oracle 조회에는 읽기 정책을, 예제 데이터 작성에는 iceberg/ 아래의 쓰기도 허용하는 정책을 연결한다.
for role in reader writer; do
    actions='"s3:GetObject"'
    if [[ $role == writer ]]; then
        actions+=',"s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"'
    fi
    cat > "$work/$role.json" <<EOF
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetBucketLocation","s3:ListBucket"],"Resource":["arn:aws:s3:::iceberg-native-poc"]},
 {"Effect":"Allow","Action":[$actions],"Resource":["arn:aws:s3:::iceberg-native-poc/iceberg/*"]}
]}
EOF
    mc admin policy create native-poc "iceberg-$role" "$work/$role.json"
    # ai-platform의 Reader 키는 /home/opc/native-iceberg-poc/config/s3-test.env (TEST_ACCESS_KEY, TEST_SECRET_KEY)에서 확인한다.
    # Writer 키는 /home/opc/native-iceberg-poc/config/polaris-s3.env (POLARIS_S3_ACCESS_KEY, POLARIS_S3_SECRET_KEY)에서 확인한다.
    user_id=$(access_id "MinIO $role access key ID")
    if ! mc admin user info native-poc "$user_id" >/dev/null 2>&1; then
        pw=$(secret "MinIO $role secret key")
        printf '%s\n%s\n' "$user_id" "$pw" | mc admin user add native-poc >/dev/null
        unset pw
    fi
    mc admin policy attach native-poc "iceberg-$role" --user "$user_id"
done
