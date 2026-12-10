#!/usr/bin/env bash
set -euo pipefail
export ORACLE_HOME=/home/oracle/app/product/oracle/dbhome
export ORACLE_SID=orcl
# db-26-2의 Oracle Home에 포함된 설치 파일을 사용한다. 먼저 00-preflight.sql로 패키지 상태를 확인한다.
admin="$ORACLE_HOME/rdbms/admin"
logs=$(mktemp -d "${TMPDIR:-/tmp}/iceberg-catcon.XXXXXXXX")
echo "catcon logs: $logs"
for file in catclouduser.sql dbms_cloud_install.sql data_studio_install.sql; do
    [[ -r $admin/$file ]] || { echo "Missing $admin/$file" >&2; exit 1; }
done
for file in catclouduser.sql dbms_cloud_install.sql data_studio_install.sql; do
    # catcon은 여러 컨테이너에서 실행된다. 각 단계의 로그를 확인한 뒤 다음 패키지를 설치한다.
    "$ORACLE_HOME/perl/bin/perl" "$admin/catcon.pl" -u SYS -force_pdb_mode 'READ WRITE' \
        -b "${file%.sql}" -d "$admin" -l "$logs" "$file"
    echo "Review $logs for $file before continuing."
    read -rp 'Type OK after reviewing this stage: ' reply
    [[ $reply == OK ]] || exit 1
done
