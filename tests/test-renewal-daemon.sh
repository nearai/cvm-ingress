#!/usr/bin/env bash
# Behaviour tests for renewal_daemon() in entrypoint.sh.
#
# Extracts the real function from entrypoint.sh, points its /certs/ paths at a
# temp dir, stubs every collaborator (sleep, lock, S3 pull/push, certbot,
# nginx, logging) and runs the loop for a fixed number of cycles under
# `set -euo pipefail`, asserting the order of calls and whether nginx reloaded:
#
#   1. lock taken, peer pushed newer cert  -> pull before renew, reload
#   2. lock taken, nothing changed         -> no reload
#   3. lock held,  peer pushed newer cert  -> pull, no renew, reload
#   4. lock held,  nothing changed         -> pull, no reload
#   5. pull fails while renewal is due     -> renew still runs, reload, loop survives
#   6. reload fails after a change         -> reload is retried on the next cycle
#
# Usage: ./tests/test-renewal-daemon.sh [path/to/entrypoint.sh]
# The optional argument defaults to the repository's entrypoint.sh.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${1:-$REPO_ROOT/entrypoint.sh}"

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

DOMAIN=example.test
export RENEWAL_INTERVAL=0  # read by the extracted renewal_daemon
F="$T/certs/$DOMAIN/fullchain.pem"
LOG="$T/calls"

if ! command -v sha256sum >/dev/null 2>&1; then
    sha256sum() { shasum -a 256 "$@"; }
fi

body="$(sed -n '/^renewal_daemon()/,/^}/p' "$SRC" | sed "s#/certs/#$T/certs/#g")"
if [[ -z "$body" ]]; then
    echo "FAIL: renewal_daemon not found in $SRC" >&2
    exit 1
fi
eval "$body"

# Collaborator stubs. They record into $LOG; behaviour is driven by globals.
log_info()  { if [[ "$1" == "Nginx reloaded" ]]; then echo -n "INFO-reloaded " >> "$LOG"; fi; }
log_warn()  { echo -n "WARN " >> "$LOG"; }
log_error() { :; }
# CYCLES full cycles run; the next sleep ends the subshell.
sleep() {
    local n=0
    [[ -f "$T/sleeps" ]] && n=$(<"$T/sleeps")
    n=$((n + 1)); echo "$n" > "$T/sleeps"
    if (( n > CYCLES )); then exit 0; fi
}
acquire_lock() { echo -n "lock " >> "$LOG"; return "$LOCK"; }
pull_certs() {
    echo -n "pull " >> "$LOG"
    case "$PULL" in
        new) echo B > "$F" ;;
        fail) return 1 ;;
    esac
    return 0
}
renew_certs() { echo -n "renew " >> "$LOG"; if [[ "$RENEW" == new ]]; then echo C > "$F"; fi; return 0; }
push_certs() { echo -n "push " >> "$LOG"; }
export_certs() { echo -n "export " >> "$LOG"; return 0; }
release_lock() { echo -n "release " >> "$LOG"; }
# Fails the first RELOAD_FAILS reloads.
nginx() {
    local n=0
    [[ -f "$T/reloads" ]] && n=$(<"$T/reloads")
    n=$((n + 1)); echo "$n" > "$T/reloads"
    if (( n <= RELOAD_FAILS )); then echo -n "RELOAD-fail " >> "$LOG"; return 1; fi
    echo -n "RELOAD-ok " >> "$LOG"
}

failures=0
# run <name> <lock rc> <pull: new|same|fail> <renew: new|same> <cycles> <reload failures> <expected calls>
run() {
    local name=$1 expected=$7 rc got
    LOCK=$2 PULL=$3 RENEW=$4 CYCLES=$5 RELOAD_FAILS=$6
    rm -rf "$T/certs" "$T/sleeps" "$T/reloads" "$LOG"
    mkdir -p "$T/certs/$DOMAIN"; echo A > "$F"; : > "$LOG"
    set +e
    ( set -euo pipefail; renewal_daemon )
    rc=$?
    set -e
    got="$(<"$LOG")"; got="${got% }"
    if [[ "$rc" -eq 0 && "$got" == "$expected" ]]; then
        echo "ok   - $name"
    else
        echo "FAIL - $name"
        echo "       expected: [$expected]"
        echo "       got:      [$got] exit=$rc"
        failures=$((failures + 1))
    fi
}

run "lock taken, peer pushed newer cert: pull before renew, reload" \
    0 new same 1 0 "lock pull renew push export release RELOAD-ok INFO-reloaded"
run "lock taken, nothing changed: no reload" \
    0 same same 1 0 "lock pull renew push export release"
run "lock held, peer pushed newer cert: pull, no renew, reload" \
    1 new same 1 0 "lock pull RELOAD-ok INFO-reloaded"
run "lock held, nothing changed: pull, no reload" \
    1 same same 1 0 "lock pull"
run "pull fails while renewal due: renew runs, reload, loop survives" \
    0 fail new 1 0 "lock pull renew push export release RELOAD-ok INFO-reloaded"
run "reload fails after a change: retried next cycle" \
    0 new same 2 1 \
    "lock pull renew push export release RELOAD-fail WARN lock pull renew push export release RELOAD-ok INFO-reloaded"

if (( failures > 0 )); then
    echo "$failures test(s) failed" >&2
    exit 1
fi
echo "All renewal daemon tests passed"
