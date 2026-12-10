# 각 셸 스크립트가 불러오는 공통 설정이다. 내부 HTTPS 요청은 사설 DNS가 가리키는 서버로 직접 보낸다.
if [[ $- != *i* ]]; then set -euo pipefail; fi
export NO_PROXY="db-26-2.subnet0lab23ai.labswoko.oraclevcn.com,polaris-443.native-iceberg.test,ai-platform.subnet0lab23ai.labswoko.oraclevcn.com,iceberg-native-poc.s3.amazonaws.com,iceberg-native-poc.s3.us-east-1.amazonaws.com,localhost,127.0.0.1${NO_PROXY:+,$NO_PROXY}"
export no_proxy="$NO_PROXY"
die() { echo "$*" >&2; exit 1; }
need_root() { [[ $EUID == 0 ]] || die 'Run with sudo'; }
local_ip() { ip -4 -o address show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$1" || die "This host does not own $1"; }
account() { id "$1" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /sbin/nologin "$1"; }
# 비밀값은 터미널에서 숨겨 입력하고 호출자에게만 전달한다.
secret() {
    local value
    read -rsp "$1: " value </dev/tty
    echo >&2
    [[ $value =~ ^[A-Za-z0-9._~+=/-]{8,}$ ]] || die 'Use 8+ characters from A-Z a-z 0-9 . _ ~ + = / - for this lab secret.'
    printf '%s' "$value"
}

access_id() {
    local value
    read -rsp "$1: " value </dev/tty
    echo >&2
    [[ $value =~ ^[A-Za-z0-9._~+=/-]{3,}$ ]] || die 'Use a MinIO key ID of at least three characters.'
    printf '%s' "$value"
}
