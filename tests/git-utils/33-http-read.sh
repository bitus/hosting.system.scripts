#!/usr/bin/env bash
# Fix 50-05 Phase 5: the HTTP service's read side -- auth, TLS, the envelope,
# the status mapping, the GET routes, resolve and /health.
#
# The server runs here as a plain process on a free port, configured through
# the environment exactly as the unit's EnvironmentFile= would do it, with
# GIT_UTILS pointed at the harness copy. The one contract under test is that
# `result` is the CLI's own document, byte-for-byte as parsed, and that a
# GET's HTTP status comes from "was a document emitted", never from the
# repo's health -- which is what the exit code carries.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-http-read
git_global_setup
trap 'http_stop' EXIT

export HTTP_TOKEN="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
export HTTP_TIMEOUT=30

echo "=== fixtures ==="
make_repo 1 hr1 hrorg hrrepo
printf 'one\n' > "$WORK/seed1/f"; push_seed 1
run 0 "add hr1" repo add hrorg/hrrepo/main -n hr1
run 0 "clone hr1" repo clone hr1 "$WORK/co1"
make_repo 2 hr2 hrorg hrrepo2
printf 'two\n' > "$WORK/seed2/f"; push_seed 2
run 0 "add hr2" repo add hrorg/hrrepo2/main -n hr2
run 0 "clone hr2" repo clone hr2 "$WORK/co2"
# a second branch of hr1's repo: two records share org/name and differ only
# in branch, which is what `resolve` must tell apart
run 0 "add hr1dev" repo add hrorg/hrrepo/dev -n hr1dev

# --- plain HTTP first --------------------------------------------------------
unset HTTP_TLS_CERTIFICATE HTTP_TLS_CERTIFICATE_KEY
http_start || { gu_total; exit 1; }
check "server log says http" "$( grep -q '(http)' "$HTTP_LOG" && echo 1 || echo 0 )"

echo "=== 68-70: authentication ==="
code_of() { curl -sk -o /dev/null -w '%{http_code}' "$@"; }
check "68: no Authorization header -> 401" "$( [ "$(code_of "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
BODY="$(curl -sk "$HTTP_URL/repositories")"
check "68: 401 body is a JSON envelope" "$( printf '%s' "$BODY" | jq -e '.ok == false and .exit_code == null and .error' >/dev/null && echo 1 || echo 0 )"
check "68: 401 is application/json" "$( curl -sk -D - -o /dev/null "$HTTP_URL/repositories" | grep -qi 'content-type: application/json' && echo 1 || echo 0 )"
check "69: wrong token -> 401" "$( [ "$(code_of -H "Authorization: Bearer ${HTTP_TOKEN}x" "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
check "69: token with one byte changed -> 401" "$( [ "$(code_of -H "Authorization: Bearer 1${HTTP_TOKEN:1}" "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
check "70: right token, Basic scheme -> 401" "$( [ "$(code_of -H "Authorization: Basic $HTTP_TOKEN" "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
check "the right token is accepted" "$( [ "$(code_of -H "Authorization: Bearer $HTTP_TOKEN" "$HTTP_URL/repositories/hr1")" = "200" ] && echo 1 || echo 0 )"

echo "=== 73: /health needs no token ==="
BODY="$(curl -sk "$HTTP_URL/health")"
check "200 without a token" "$( [ "$(code_of "$HTTP_URL/health")" = "200" ] && echo 1 || echo 0 )"
check "draining: false" "$( printf '%s' "$BODY" | jq -e '.ok == true and .result.draining == false' >/dev/null && echo 1 || echo 0 )"
check "reveals nothing else" "$( printf '%s' "$BODY" | jq -e '.result | keys == ["draining"]' >/dev/null && echo 1 || echo 0 )"

echo "=== 74-76: routing ==="
http GET /nope
check "74: unknown route -> 404 envelope" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .ok)" = "false" ] && echo 1 || echo 0 )"
http GET /repositories/hr1/nope
check "74: unknown deeper route -> 404" "$( [ "$HTTP_CODE" = "404" ] && echo 1 || echo 0 )"
http DELETE /repositories
check "75: DELETE /repositories -> 405" "$( [ "$HTTP_CODE" = "405" ] && [ "$(hj .error)" = "method not allowed" ] && echo 1 || echo 0 )"
http POST /repositories
check "75: POST /repositories -> 405" "$( [ "$HTTP_CODE" = "405" ] && echo 1 || echo 0 )"
head -c 102400 /dev/zero | tr '\0' 'x' > "$WORK/big.json"
http POST /repositories/resolve --data-binary "@$WORK/big.json" -H 'Content-Type: application/json'
check "76: 100 KiB body -> 413" "$( [ "$HTTP_CODE" = "413" ] && echo 1 || echo 0 )"
check "the server survived it" "$( [ "$(code_of "$HTTP_URL/health")" = "200" ] && echo 1 || echo 0 )"

echo "=== 78: GET /repositories, three healthy records ==="
http GET /repositories
check "200" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
check "ok true, exit_code 0" "$( [ "$(hj .ok)" = "true" ] && [ "$(hj .exit_code)" = "0" ] && echo 1 || echo 0 )"
check "result is an array of three" "$( [ "$(hj '.result | length')" = "3" ] && echo 1 || echo 0 )"
check "ids present" "$( [ "$(hj '[.result[].id] | sort | join(",")')" = "hr1,hr1dev,hr2" ] && echo 1 || echo 0 )"

echo "=== 112 (pass-through half): HTTP_TIMEOUT reaches repo status as -t ==="
# a shim in front of the harness copy records every argv it is given
SHIM="$WORK/shim"; ARGLOG="$WORK/argv.log"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexec bash "%s" "$@"\n' "$ARGLOG" "$GU" > "$SHIM"; chmod +x "$SHIM"
http_stop; GU_REAL="$GU"; GU="$SHIM"; http_start || { gu_total; exit 1; }; GU="$GU_REAL"
: > "$ARGLOG"
http GET /repositories
check "repo status --all got -t 30" "$( grep -q '^repo status --all -t 30 --output-format json$' "$ARGLOG" && echo 1 || echo 0 )"
check "and repo list was asked for the count first" "$( head -n1 "$ARGLOG" | grep -q '^repo list$' && echo 1 || echo 0 )"
: > "$ARGLOG"
http GET /repositories/hr1
check "repo status <key> got -t 30" "$( grep -q '^repo status hr1 -t 30 --output-format json$' "$ARGLOG" && echo 1 || echo 0 )"
http_stop; http_start || { gu_total; exit 1; }

echo "=== 81-83: GET /repositories/:key ==="
http GET /repositories/hr1
check "81: 200, a single object" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj '.result | type')" = "object" ] && echo 1 || echo 0 )"
check "81: it is hr1" "$( [ "$(hj .result.id)" = "hr1" ] && echo 1 || echo 0 )"
check "81: location document carries commit and pinned_ref" "$( printf '%s' "$HTTP_BODY" | jq -e '.result.locations[0] | has("commit") and has("pinned_ref")' >/dev/null && echo 1 || echo 0 )"
http GET '/repositories/bad%20key'
check "82: a key with a space -> 400, never reaches git-utils" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
# curl squashes /repositories/.. to / before sending unless told not to
http GET '/repositories/..' --path-as-is
check "82: '..' -> 400, from the server not from git-utils" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
http GET '/repositories/.' --path-as-is
check "82: '.' -> 400" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
http GET '/repositories/a;b'
check "82: 'a;b' -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http GET /repositories/unknown
check "83: unknown key -> 404, exit_code 5" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && [ "$(hj .ok)" = "false" ] && echo 1 || echo 0 )"
check "83: error is git-utils' own last stderr line" "$( hj .error | grep -q "no repo registered for key 'unknown'" && echo 1 || echo 0 )"

echo "=== 104: result is jq-equal to the CLI's own document ==="
http GET /repositories/hr1
CLI="$(cd "$WORK" && bash "$GU" repo status hr1 -t 30 --output-format json </dev/null 2>/dev/null)"
check "byte-for-byte as parsed" "$( [ "$(hj '.result' | jq -cS .)" = "$(printf '%s' "$CLI" | jq -cS .)" ] && echo 1 || echo 0 )"
http GET /repositories
CLI="$(cd "$WORK" && bash "$GU" repo status --all -t 30 --output-format json </dev/null 2>/dev/null)"
check "--all too" "$( [ "$(hj '.result' | jq -cS .)" = "$(printf '%s' "$CLI" | jq -cS .)" ] && echo 1 || echo 0 )"

echo "=== 79: one unhealthy repo is still a 200 -- the exit code is its health ==="
rm -rf "$WORK/co2"                                   # hr2's only location is gone
http GET /repositories
check "200, not 500" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
check "ok true, exit_code 1" "$( [ "$(hj .ok)" = "true" ] && [ "$(hj .exit_code)" = "1" ] && echo 1 || echo 0 )"
check "both repos still present" "$( [ "$(hj '.result | length')" = "3" ] && echo 1 || echo 0 )"
check "hr2 reports its failure inside the document" "$( [ "$(hj '.result[] | select(.id == "hr2") | .status.code')" = "5" ] && echo 1 || echo 0 )"
http GET /repositories/hr2
check "single unhealthy repo: 200 with exit_code 5, not 404" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"

echo "=== 84-88: resolve ==="
http POST /repositories/resolve -d '{"key":"hr1"}'
check "84: by key -> 200" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .result.id)" = "hr1" ] && echo 1 || echo 0 )"
check "84: private_key and public_key stripped" "$( printf '%s' "$HTTP_BODY" | jq -e '.result | (has("private_key") or has("public_key")) | not' >/dev/null && echo 1 || echo 0 )"
check "84: the rest of the record is intact" "$( printf '%s' "$HTTP_BODY" | jq -e '.result | .org == "hrorg" and .branch == "main" and has("locations")' >/dev/null && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"org":"hrorg","name":"hrrepo","branch":"dev"}'
check "85: org/name/branch picks the dev record, not main" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .result.id)" = "hr1dev" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"org":"hrorg","name":"hrrepo","branch":"main"}'
check "85: and main picks hr1" "$( [ "$(hj .result.id)" = "hr1" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"org":"hrorg","name":"hrrepo"}'
check "86: org/name without branch -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"key":"hr1","org":"hrorg"}'
check "87: key with org -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"id":"hr1"}'
check "88: id is an alias of key" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .result.id)" = "hr1" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"id":"hr1","key":"hr1"}'
check "both spellings at once -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"key":"nope"}'
check "unknown key -> 404, exit_code 5" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"
# org and name need three characters to be valid at all (that is a 400);
# a well-formed name nobody registered is the 404
http POST /repositories/resolve -d '{"org":"xorg","name":"yname","branch":"z"}'
check "unknown full name -> 404, exit_code 5" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"org":"x","name":"y","branch":"z"}'
check "a too-short org is git-utils' 2 -> 400" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "2" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"key":"../etc"}'
check "a key that is not a key -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"org":"h/r","name":"x","branch":"y"}'
check "a slash inside a part -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d 'not json'
check "malformed body -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '[1,2]'
check "a JSON array -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/resolve
check "no body at all -> 400 (neither form given)" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"

echo "=== 103: git-utils dies with no document -> 500, error is its last stderr line ==="
chmod 000 "$(store)"
http GET /repositories/hr1
chmod 600 "$(store)"
check "500" "$( [ "$HTTP_CODE" = "500" ] && echo 1 || echo 0 )"
check "ok false, exit_code carried" "$( [ "$(hj .ok)" = "false" ] && [ "$(hj .exit_code)" != "null" ] && echo 1 || echo 0 )"
check "error is a git-utils message" "$( hj .error | grep -q 'repositories.json' && echo 1 || echo 0 )"

echo "=== 77: the token never appears in the log ==="
check "requests were logged" "$( grep -q 'GET /repositories/hr1 -> 200' "$HTTP_LOG" && echo 1 || echo 0 )"
check "argv was logged without the token" "$( grep -q 'run: repo status hr1' "$HTTP_LOG" && echo 1 || echo 0 )"
check "the token is nowhere in the log" "$( grep -q "$HTTP_TOKEN" "$HTTP_LOG" && echo 0 || echo 1 )"
check "nor its first 16 characters" "$( grep -q "${HTTP_TOKEN:0:16}" "$HTTP_LOG" && echo 0 || echo 1 )"

echo "=== 80: an empty store -> 404, exit_code 5 ==="
run 0 "delete hr1" repo delete hr1
run 0 "delete hr1dev" repo delete hr1dev
run 0 "delete hr2" repo delete hr2
http GET /repositories
check "404" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"
http_stop

echo "=== 71-72: TLS ==="
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
    -subj "/CN=test" -keyout "$WORK/k.pem" -out "$WORK/c.pem" >/dev/null 2>&1
export HTTP_TLS_CERTIFICATE="$WORK/c.pem" HTTP_TLS_CERTIFICATE_KEY="$WORK/k.pem"
http_start || { gu_total; exit 1; }
check "server log says https" "$( grep -q '(https)' "$HTTP_LOG" && echo 1 || echo 0 )"
check "https /health answers" "$( [ "$(code_of "$HTTP_URL/health")" = "200" ] && echo 1 || echo 0 )"
PLAIN="http://127.0.0.1:$HTTP_PORT"
check "71: plain http against the TLS port fails" "$( curl -s -m 5 -o /dev/null "$PLAIN/health" 2>/dev/null && echo 0 || echo 1 )"
check "71: and yields no plaintext body" "$( [ -z "$(curl -s -m 5 "$PLAIN/health" 2>/dev/null)" ] && echo 1 || echo 0 )"
FILE_FP="$(openssl x509 -in "$WORK/c.pem" -noout -fingerprint -sha256 | sed 's/^.*=//')"
WIRE_FP="$(openssl s_client -connect "127.0.0.1:$HTTP_PORT" </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 | sed 's/^.*=//')"
check "72: fingerprint on the wire matches the certificate file" "$( [ -n "$WIRE_FP" ] && [ "$WIRE_FP" = "$FILE_FP" ] && echo 1 || echo 0 )"
check "auth still enforced over TLS" "$( [ "$(code_of "$HTTP_URL/repositories")" = "401" ] && echo 1 || echo 0 )"
http_stop

echo "=== configuration is validated before the socket opens ==="
cfg_exit() { ( export "$@"; GIT_UTILS="$GU" timeout 5 python3 "$HTTP_SRC" >/dev/null 2>"$WORK/cfg.err"; echo $? ); }
check "short token -> exit 2" "$( [ "$(cfg_exit HTTP_TOKEN=short HTTP_PORT=1)" = "2" ] && grep -q 'HTTP_TOKEN' "$WORK/cfg.err" && echo 1 || echo 0 )"
check "bad port -> exit 2" "$( [ "$(cfg_exit HTTP_PORT=70000)" = "2" ] && grep -q 'HTTP_PORT' "$WORK/cfg.err" && echo 1 || echo 0 )"
check "non-numeric timeout -> exit 2" "$( [ "$(cfg_exit HTTP_PORT=1 HTTP_TIMEOUT=soon)" = "2" ] && echo 1 || echo 0 )"
check "one TLS variable -> exit 2" "$( [ "$(cfg_exit HTTP_PORT=1 HTTP_TLS_CERTIFICATE=$WORK/c.pem HTTP_TLS_CERTIFICATE_KEY=)" = "2" ] && echo 1 || echo 0 )"
check "unreadable certificate -> exit 2" "$( [ "$(cfg_exit HTTP_PORT=1 HTTP_TLS_CERTIFICATE=$WORK/none.pem HTTP_TLS_CERTIFICATE_KEY=$WORK/k.pem)" = "2" ] && echo 1 || echo 0 )"
check "py_compile clean" "$( python3 -m py_compile "$HTTP_SRC" 2>/dev/null && echo 1 || echo 0 )"

gu_total
