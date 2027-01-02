#!/usr/bin/env bash
# acquire_lock: a fresh lock is respected, a stale or malformed one is taken over.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
HOSTNAME=me LOCK_TTL=600
log_info() { :; }
log_warn() { :; }
s3_exists() { return 0; }
s3_download() { cp "$WORK/lock" "$2"; }
s3_upload() { cp "$1" "$WORK/uploaded"; }
s3_delete() { :; }
# shellcheck source=../lib/lock.sh
source lib/lock.sh

check() { # name expected lock-content
    local got=taken
    printf '%s' "$3" > "$WORK/lock"
    rm -f "$WORK/uploaded"
    acquire_lock || got=held
    [[ "$got" == "$2" ]] || { echo "FAIL: $1: expected $2, got $got"; exit 1; }
    echo "ok: $1"
}

now=$(date +%s)
check "fresh lock of another host" held "{\"holder\": \"other\", \"timestamp\": $now}"
check "own fresh lock" taken "{\"holder\": \"me\", \"timestamp\": $now}"
check "stale lock" taken "{\"holder\": \"other\", \"timestamp\": $((now - 601))}"
check "no timestamp" taken '{"holder": "other"}'
check "not json" taken 'x'
for value in '"abc"' '"08"' '-5' '1.5' '"12 34"'; do
    check "timestamp $value" taken "{\"holder\": \"other\", \"timestamp\": $value}"
done
echo "all passed"
