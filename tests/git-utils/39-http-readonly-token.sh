#!/usr/bin/env bash
# Fix 50-06 Phase 5: the read-only token. Spec cases 90-98, and the server's
# half of 100.
#
# The route table's third column is a scope now, and a second token carries
# only "read". Four things could look right and be wrong:
#
#   * A refused write must run NOTHING. Case 92 does not stop at the 403: a
#     git-utils that counts its own invocations stands between the server
#     and the real one, and the count must not move.
#   * 401 and 403 are different statements. An unknown token on a write
#     route is 401 -- 403 would tell a stranger the route exists and what it
#     takes. Only a token that already proved itself is told "read-only".
#   * Scope belongs to the route, not the method: resolve is a POST, and the
#     read-only token may use it.
#   * An unconfigured read-only token is no token, not an empty one -- an
#     empty secret would be matched by an empty bearer.
#
# The server runs as a plain process, as in suites 33 and 34. setup's half
# (the .env line and its validation) is in suite 35, which needs systemd.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-http-ro
git_global_setup
trap 'http_stop' EXIT

FULL="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
RO="aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffff0000000011111111"
export HTTP_TOKEN="$FULL"
export HTTP_TIMEOUT=30 HTTP_TIMEOUT_UPDATE=30 HTTP_TIMEOUT_REDEPLOY=30
unset HTTP_TLS_CERTIFICATE HTTP_TLS_CERTIFICATE_KEY

echo "=== fixtures ==="
make_repo 1 hk1 hkorg hkrepo
printf 'one\n' > "$WORK/seed1/f"; push_seed 1
run 0 "add hk1" repo add hkorg/hkrepo/main -n hk1
run 0 "clone hk1" repo clone hk1 "$WORK/co1"

# A git-utils that records every invocation and then is the real one. The
# server is pointed at it, so "nothing was run" is a count, not an inference.
CALLS="$WORK/gu-calls.log"
cat > "$WORK/gu-count" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$CALLS"
exec bash "$GU" "\$@"
EOF
chmod +x "$WORK/gu-count"
calls() { if [ -f "$CALLS" ]; then wc -l < "$CALLS"; else echo 0; fi; }

# as <token> <method> <path> [curl args...] -- one request with THAT token
as() { local HTTP_TOKEN="$1"; shift; http "$@"; }
code_of() { curl -sk -o /dev/null -w '%{http_code}' "$@"; }
start() { GU="$WORK/gu-count" http_start; }

export HTTP_TOKEN_READONLY="$RO"
start || { gu_total; exit 1; }

echo "=== 93: the full token, every route -- as before ==="
as "$FULL" GET /repositories
check "93: list -> 200" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
as "$FULL" GET /repositories/hk1
check "93: status -> 200" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "0" ] && echo 1 || echo 0 )"
as "$FULL" POST /repositories/resolve -d '{"key":"hk1"}'
check "93: resolve -> 200" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
N0="$(calls)"
as "$FULL" POST /repositories/hk1/update -d '{}'
check "93: update -> 200, nothing to do (22)" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "22" ] && echo 1 || echo 0 )"
check "93: and git-utils WAS run for it" "$( [ "$(calls)" -gt "$N0" ] && echo 1 || echo 0 )"
N0="$(calls)"
as "$FULL" POST /repositories/hk1/redeploy -d '{}'
check "93: redeploy is let through to git-utils (whatever it then says)" \
    "$( [ "$HTTP_CODE" != "401" ] && [ "$HTTP_CODE" != "403" ] && [ "$(hj .exit_code)" != "null" ] && [ "$(calls)" -gt "$N0" ] && echo 1 || echo 0 )"

echo "=== 90-91: the read-only token on the read routes ==="
as "$RO" GET /repositories
check "90: list -> 200" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .ok)" = "true" ] && echo 1 || echo 0 )"
as "$RO" GET /repositories/hk1
check "90: status -> 200, the CLI's own document" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "0" ] && [ "$(hj .result.id)" = "hk1" ] && echo 1 || echo 0 )"
as "$RO" POST /repositories/resolve -d '{"key":"hk1"}'
check "91: resolve is a POST that only reads -> 200" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .ok)" = "true" ] && echo 1 || echo 0 )"
as "$RO" GET /repositories/nosuch
check "90: an unknown key is still 404 -- the token changes nothing about that" "$( [ "$HTTP_CODE" = "404" ] && echo 1 || echo 0 )"

echo "=== 92: the read-only token on the write routes ==="
N0="$(calls)"
as "$RO" POST /repositories/hk1/update -d '{}'
check "92: update -> 403" "$( [ "$HTTP_CODE" = "403" ] && echo 1 || echo 0 )"
check "92: ok false, exit_code null, and it says why" \
    "$( printf '%s' "$HTTP_BODY" | jq -e '.ok == false and .exit_code == null and .error == "read-only token" and (has("result") | not)' >/dev/null 2>&1 && echo 1 || echo 0 )"
as "$RO" POST /repositories/hk1/redeploy -d '{}'
check "92: redeploy -> 403" "$( [ "$HTTP_CODE" = "403" ] && [ "$(hj .error)" = "read-only token" ] && echo 1 || echo 0 )"
# The scope is decided before the request is looked at any further: not the
# body, not whether the key exists.
as "$RO" POST /repositories/hk1/update -d 'this is not json'
check "92: a malformed body is still 403, not 400" "$( [ "$HTTP_CODE" = "403" ] && echo 1 || echo 0 )"
as "$RO" POST /repositories/nosuch/update -d '{}'
check "92: an unknown key is still 403, not 404" "$( [ "$HTTP_CODE" = "403" ] && echo 1 || echo 0 )"
check "92: nothing was run -- git-utils was not invoked once across all four" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"
as "$RO" GET /repositories/hk1/update
check "a GET on a write route is 405 for either token, as before" "$( [ "$HTTP_CODE" = "405" ] && echo 1 || echo 0 )"

echo "=== 94: an unknown token is 401 everywhere -- never 403 ==="
N0="$(calls)"
as "${RO}x" POST /repositories/hk1/update -d '{}'
check "94: unknown token on a write route -> 401" "$( [ "$HTTP_CODE" = "401" ] && [ "$(hj .error)" = "unauthorized" ] && echo 1 || echo 0 )"
as "1${RO:1}" GET /repositories
check "94: the read-only token with one byte changed -> 401" "$( [ "$HTTP_CODE" = "401" ] && echo 1 || echo 0 )"
as "${RO:0:63}" GET /repositories
check "94: the read-only token one character short -> 401" "$( [ "$HTTP_CODE" = "401" ] && echo 1 || echo 0 )"
check "94: no token on a write route -> 401" \
    "$( [ "$(code_of -X POST -d '{}' "$HTTP_URL/repositories/hk1/update")" = "401" ] && echo 1 || echo 0 )"
check "94: the read-only token under the Basic scheme -> 401" \
    "$( [ "$(code_of -H "Authorization: Basic $RO" "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
check "94: none of those ran anything" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"
check "/health needs no token at all" "$( [ "$(code_of "$HTTP_URL/health")" = "200" ] && echo 1 || echo 0 )"

echo "=== 98: the request log ==="
check "98: a read with the read-only token is logged as scope=read" \
    "$( grep -qE 'GET /repositories/hk1 -> 200 .*scope=read$' "$HTTP_LOG" && echo 1 || echo 0 )"
check "98: the same read with the full token as scope=write" \
    "$( grep -qE 'GET /repositories/hk1 -> 200 .*scope=write$' "$HTTP_LOG" && echo 1 || echo 0 )"
check "98: the refused write names the scope that was presented" \
    "$( grep -qE 'POST /repositories/hk1/update -> 403 .*scope=read$' "$HTTP_LOG" && echo 1 || echo 0 )"
check "98: a 401 carries no scope" \
    "$( grep -qE 'POST /repositories/hk1/update -> 401 .*scope=-$' "$HTTP_LOG" && echo 1 || echo 0 )"
check "98: nor does the public route" "$( grep -qE 'GET /health -> 200 .*scope=-$' "$HTTP_LOG" && echo 1 || echo 0 )"
check "98: the full token is nowhere in the log, nor its first 16 characters" \
    "$( grep -q "${FULL:0:16}" "$HTTP_LOG" && echo 0 || echo 1 )"
check "98: the read-only token is nowhere in the log, nor its first 16 characters" \
    "$( grep -q "${RO:0:16}" "$HTTP_LOG" && echo 0 || echo 1 )"
http_stop

echo "=== 95: HTTP_TOKEN_READONLY empty ==="
export HTTP_TOKEN_READONLY=""
start || { gu_total; exit 1; }
as "$RO" GET /repositories
check "95: what used to be the read-only token -> 401" "$( [ "$HTTP_CODE" = "401" ] && echo 1 || echo 0 )"
as "$RO" POST /repositories/hk1/update -d '{}'
check "95: and 401 on a write route too -- not 403" "$( [ "$HTTP_CODE" = "401" ] && echo 1 || echo 0 )"
check "95: an empty bearer -> 401" \
    "$( [ "$(code_of -H 'Authorization: Bearer ' "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
check "95: a bearer of spaces -> 401" \
    "$( [ "$(code_of -H 'Authorization: Bearer    ' "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
as "$FULL" GET /repositories/hk1
check "95: the full token is unaffected" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
http_stop

echo "=== 100: the variable absent altogether -- an .env from before it existed ==="
unset HTTP_TOKEN_READONLY
start || { gu_total; exit 1; }
check "100: the service starts" "$( [ "$(code_of "$HTTP_URL/health")" = "200" ] && echo 1 || echo 0 )"
as "$RO" GET /repositories
check "100: and there is no read-only access" "$( [ "$HTTP_CODE" = "401" ] && echo 1 || echo 0 )"
as "$FULL" GET /repositories
check "100: the full token works as it always did" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
http_stop

echo "=== 95: unconfigured is None, never an empty secret ==="
# The two empty-bearer requests above DO reach the comparison: with the
# unconfigured token held as b"" instead of None, both come back 200 (run
# against exactly that fault to be sure). This asks Config for the cause
# directly, so a failure here says what is wrong and not only that it is.
python3 - "$HTTP_SRC" "$GU" > "$WORK/cfg-unit.out" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("srv", sys.argv[1])
srv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(srv)
base = {"HTTP_TOKEN": "a" * 32, "GIT_UTILS": sys.argv[2]}
assert srv.Config(dict(base)).token_ro is None, "absent"
assert srv.Config(dict(base, HTTP_TOKEN_READONLY="")).token_ro is None, "empty"
assert srv.Config(dict(base, HTTP_TOKEN_READONLY="b" * 32)).token_ro == b"b" * 32, "set"
print("ok")
PY
check "95: absent and empty both give no second token; a set one is kept" \
    "$( [ "$(cat "$WORK/cfg-unit.out")" = "ok" ] && echo 1 || echo 0 )"

echo "=== 96-97: a bad read-only token stops the server before the socket opens ==="
cfg_exit() { ( export "$@"; GIT_UTILS="$GU" timeout 5 python3 "$HTTP_SRC" >/dev/null 2>"$WORK/cfg.err"; echo $? ); }
check "96: shorter than 32 -> exit 2, naming the variable" \
    "$( [ "$(cfg_exit HTTP_PORT=1 HTTP_TOKEN_READONLY=short)" = "2" ] && grep -q 'HTTP_TOKEN_READONLY' "$WORK/cfg.err" && echo 1 || echo 0 )"
check "96: 31 characters -> exit 2" \
    "$( [ "$(cfg_exit HTTP_PORT=1 HTTP_TOKEN_READONLY="${RO:0:31}")" = "2" ] && echo 1 || echo 0 )"
# Port 1 cannot be bound by an ordinary user, so a configuration that PASSES
# validation dies differently -- that difference is the assertion.
if [ "$(id -u)" -ne 0 ]; then
    check "96: 32 characters passes validation" \
        "$( [ "$(cfg_exit HTTP_PORT=1 HTTP_TOKEN_READONLY="${RO:0:32}")" != "2" ] && echo 1 || echo 0 )"
else
    skip "96: 32 characters passes validation" "running as root, port 1 can be bound"
fi
check "97: equal to the full token -> exit 2" \
    "$( [ "$(cfg_exit HTTP_PORT=1 HTTP_TOKEN_READONLY="$FULL")" = "2" ] && echo 1 || echo 0 )"
check "97: and the message names both variables" \
    "$( grep -q 'HTTP_TOKEN_READONLY' "$WORK/cfg.err" && grep -q 'differ from HTTP_TOKEN' "$WORK/cfg.err" && echo 1 || echo 0 )"
check "96-97: neither message contains a token" \
    "$( grep -q "${FULL:0:16}" "$WORK/cfg.err" && echo 0 || echo 1 )"
check "py_compile clean" "$( python3 -m py_compile "$HTTP_SRC" 2>/dev/null && echo 1 || echo 0 )"

gu_total
