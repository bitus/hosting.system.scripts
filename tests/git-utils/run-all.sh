#!/usr/bin/env bash
# Runs every git-utils suite and prints a summary.
#
#   bash tests/run-all.sh            # all suites
#   bash tests/run-all.sh 01 06      # only the named ones
#
# Requires: git, jq, flock, ssh-keygen, docker compose (v2), yq, python3,
# curl, openssl. Suite 35 also needs systemd and passwordless sudo, and
# skips itself out loud without them.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

if [ "$#" -gt 0 ]; then
    mapfile -t SUITES < <(for p in "$@"; do ls "$p"*.sh 2>/dev/null; done)
else
    mapfile -t SUITES < <(ls [0-9][0-9]-*.sh 2>/dev/null)
fi

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0
FAILED_SUITES=()

for s in "${SUITES[@]}"; do
    echo "═══ $s ═══"
    # stdin from /dev/null: a suite that reaches an unexpected confirm()
    # prompt must fail fast instead of blocking the whole run forever on a
    # read that will never be answered.
    out="$(bash "$s" 2>&1 </dev/null)"
    echo "$out" | grep -E '^(FAIL|SKIP|TOTAL)' || true
    line="$(echo "$out" | grep '^TOTAL:' | tail -1)"
    p="$(echo "$line" | sed -n 's/^TOTAL: \([0-9]*\) passed.*/\1/p')"
    f="$(echo "$line" | sed -n 's/.* \([0-9]*\) failed\(, .*\)\?$/\1/p')"
    k="$(echo "$line" | sed -n 's/.* \([0-9]*\) skipped$/\1/p')"
    TOTAL_SKIP=$(( TOTAL_SKIP + ${k:-0} ))
    TOTAL_PASS=$(( TOTAL_PASS + ${p:-0} ))
    TOTAL_FAIL=$(( TOTAL_FAIL + ${f:-0} ))
    [ "${f:-0}" -eq 0 ] || FAILED_SUITES+=("$s")
    echo
done

echo "═══════════════════════════════"
if [ "$TOTAL_SKIP" -gt 0 ]; then
    echo "GRAND TOTAL: $TOTAL_PASS passed, $TOTAL_FAIL failed, $TOTAL_SKIP skipped"
else
    echo "GRAND TOTAL: $TOTAL_PASS passed, $TOTAL_FAIL failed"
fi
if [ "${#FAILED_SUITES[@]}" -gt 0 ]; then
    echo "failing suites: ${FAILED_SUITES[*]}"
    exit 1
fi
