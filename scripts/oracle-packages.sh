#!/usr/bin/env bash
set -euo pipefail
: "${ORACLE_HOME:?Set ORACLE_HOME}" "${ORACLE_SID:?Set the local CDB instance}"
admin="$ORACLE_HOME/rdbms/admin"
logs=$(mktemp -d "${TMPDIR:-/tmp}/iceberg-catcon.XXXXXXXX")
echo "catcon logs: $logs"
for file in catclouduser.sql dbms_cloud_install.sql data_studio_install.sql; do
    [[ -r $admin/$file ]] || { echo "Missing $admin/$file" >&2; exit 1; }
done
for file in catclouduser.sql dbms_cloud_install.sql data_studio_install.sql; do
    "$ORACLE_HOME/perl/bin/perl" "$admin/catcon.pl" -u SYS -force_pdb_mode 'READ WRITE' \
        -b "${file%.sql}" -d "$admin" -l "$logs" "$file"
    echo "Review $logs for $file before continuing."
    read -rp 'Type OK after reviewing this stage: ' reply
    [[ $reply == OK ]] || exit 1
done
