# Source from the Bash scripts in this directory.
if [[ $- != *i* ]]; then set -euo pipefail; fi
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
set -a
source "$ROOT/config/lab.env"
set +a
export GLOBAL_HOST="$BUCKET.s3.amazonaws.com" REGIONAL_HOST="$BUCKET.s3.$REGION.amazonaws.com"
export NO_PROXY="${NO_PROXY:-localhost,127.0.0.1},$POLARIS_HOST,$MINIO_HOST,$GLOBAL_HOST,$REGIONAL_HOST,$DB_HOST"
export no_proxy="$NO_PROXY"
die() { echo "$*" >&2; exit 1; }
need_root() { [[ $EUID == 0 ]] || die 'Run with sudo'; }
local_ip() { ip -4 -o address show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$1" || die "This host does not own $1"; }
account() { id "$1" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /sbin/nologin "$1"; }
secret() {
    local value
    read -rsp "$1: " value </dev/tty
    echo >&2
    [[ $value =~ ^[A-Za-z0-9._~+=/-]{8,}$ ]] || die 'Use 8+ characters from A-Z a-z 0-9 . _ ~ + = / - for this lab secret.'
    printf '%s' "$value"
}
