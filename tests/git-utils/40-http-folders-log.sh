#!/usr/bin/env bash
# Fix 50-06 Phase 6: GET /repositories/:key/folders and
# GET /repositories/:key/folders/:index/log. Spec cases 101-121, 158-167.
#
# Needs a real docker daemon: the log endpoint is a proxy, and what it must
# equal is what the CLI says about a real project.
#
# The endpoint puts free text from a URL into an argv, which nothing in this
# service did before. So beyond "the right document comes back":
#
#   * A refused request runs NOTHING. Every 400 here is followed by a count
#     of git-utils invocations, which must not have moved.
#   * A value is refused for what it IS, including what a careless pattern
#     lets through: a trailing newline (Python's `$` matches before one), a
#     NUL (an exception, and a 500, if it reaches the argv), a digit from
#     another script.
#   * What is let through arrives as ONE argument. `filter=-x` must filter
#     by "-x", and the argv is read back from a shim to see how it was sent.
#   * The answer to "which folder was that" is in the document, and is
#     checked against the store, not against the request.
#
# The server runs as a plain process, as in suites 33, 34 and 39.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-http-flog
git_global_setup

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    skip "the whole folders/log endpoint suite" "no docker daemon"
    gu_total
    exit $?
fi

A="$WORK/h40a"; B="$WORK/h40b"; PLAIN="$WORK/h40plain"
# By project name, not by folder: gu_init has already removed the folder a
# previous run's containers came from.
down() { docker compose -p "$1" down --remove-orphans >/dev/null 2>&1 || true; }
cleanup() { http_stop; kill $(jobs -p) 2>/dev/null; down h40a; down h40b; sbin_restore; }
trap cleanup EXIT
down h40a; down h40b

FULL="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
RO="aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffff0000000011111111"
export HTTP_TOKEN="$FULL" HTTP_TOKEN_READONLY="$RO"
export HTTP_TIMEOUT=30 HTTP_TIMEOUT_UPDATE=30 HTTP_TIMEOUT_REDEPLOY=30
unset HTTP_TLS_CERTIFICATE HTTP_TLS_CERTIFICATE_KEY

# the suite touches server.py for the drain case, so it runs a copy
cp "$HTTP_SRC" "$WORK/server.py"; HTTP_SRC="$WORK/server.py"

echo "=== fixtures ==="
make_repo 1 hf1 hforg hfrepo
# Both services say their piece and exit: a stopped container keeps its log,
# and a log that has stopped growing can be compared exactly.
cat > "$WORK/seed1/compose.yml" <<'YML'
services:
  web:
    image: alpine:3.20
    command: sh -c 'for i in 1 2 3 4 5 6; do echo "web $$i"; done; echo "opt -x here"'
  worker:
    image: alpine:3.20
    command: sh -c 'echo "worker 1"; echo "worker 2"'
YML
push_seed 1
run 0 "add hf1" repo add hforg/hfrepo/main -n hf1
run 0 "clone hf1 to A" repo clone hf1 "$A"
run 0 "clone hf1 to B" repo clone hf1 "$B"
make_repo 2 hf2 hforg hfplain
printf 'x\n' > "$WORK/seed2/f"; push_seed 2
run 0 "add hf2" repo add hforg/hfplain/main -n hf2
run 0 "clone hf2: a checkout with no compose file" repo clone hf2 "$PLAIN"
make_repo 3 hf3 hforg hfnone
printf 'x\n' > "$WORK/seed3/f"; push_seed 3
run 0 "add hf3: a record with no location at all" repo add hforg/hfnone/main -n hf3

( cd "$A" && docker compose up -d --quiet-pull >/dev/null 2>&1 )
for _ in $(seq 1 60); do
    [ -z "$(cd "$A" && docker compose ps -q --status running 2>/dev/null)" ] && break
    sleep 0.5
done
TOTAL_LINES=9                             # web 7, worker 2
cli() { ( cd "$WORK" && bash "$GU" "$@" --output-format json 2>/dev/null ); }
CLI_ALL="$(cli folder log "$A")"
check "fixture: the project has logged its nine lines and stopped" \
    "$( [ "$(printf '%s' "$CLI_ALL" | jq '.lines | length')" = "$TOTAL_LINES" ] \
        && [ -z "$(cd "$A" && docker compose ps -q --status running)" ] && echo 1 || echo 0 )"

# A git-utils that counts and records every invocation, can be made slow,
# and then is the real one.
SHIM="$WORK/shim"; ARGLOG="$WORK/argv.log"; CALLS="$WORK/calls"
: > "$ARGLOG"; : > "$CALLS"
cat > "$SHIM" <<EOF
#!/usr/bin/env bash
printf x >> "$CALLS"
printf '%s\n' "\$*" >> "$ARGLOG"
if [ "\$1 \$2" = "repo update" ] && [ -f "$WORK/slow" ]; then
    : > "$WORK/started"; sleep "\$(cat "$WORK/slow")"; : > "$WORK/done"
fi
if [ "\$1 \$2" = "repo folders" ] && [ -f "$WORK/slow-folders" ]; then
    sleep "\$(cat "$WORK/slow-folders")"
fi
exec bash "$GU" "\$@"
EOF
chmod +x "$SHIM"
calls()  { wc -c < "$CALLS"; }
logs_run() { grep -c '^folder log ' "$ARGLOG"; }
start()  { local real="$GU"; GU="$SHIM"; http_start; local rc=$?; GU="$real"; return "$rc"; }
as()     { local HTTP_TOKEN="$1"; shift; http "$@"; }
code_of() { curl -sk -o /dev/null -w '%{http_code}' "$@"; }
# same <json> <json> -- equal as documents, whatever the key order
same()   { [ "$(printf '%s' "$1" | jq -S -c . 2>/dev/null)" = "$(printf '%s' "$2" | jq -S -c . 2>/dev/null)" ]; }
res()    { printf '%s' "$HTTP_BODY" | jq -c '.result' 2>/dev/null; }
rlines() { printf '%s' "$HTTP_BODY" | jq '.result.lines | length' 2>/dev/null; }
rtest()  { printf '%s' "$HTTP_BODY" | jq -e "$1" >/dev/null 2>&1 && echo 1 || echo 0; }
LOG0="/repositories/hf1/folders/0/log"
# bad <query> <description> -- refused by the SERVER: 400, and no exit code
bad() {
    http GET "$LOG0?$1"
    check "$2 -> 400" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .ok)" = "false" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
}

start || { gu_total; exit 1; }

echo "=== 101-103: GET /repositories/:key/folders ==="
http GET /repositories/hf1/folders
check "101: 200, ok, exit_code 0" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .ok)" = "true" ] && [ "$(hj .exit_code)" = "0" ] && echo 1 || echo 0 )"
check "101: the array, each element with its index, in the store's order" \
    "$( printf '%s' "$HTTP_BODY" | jq -e --arg a "$A" --arg b "$B" \
        '.result == [{index: 0, id: "hf1", path: $a}, {index: 1, id: "hf1", path: $b}]' >/dev/null 2>&1 && echo 1 || echo 0 )"
check "101: exactly what the CLI prints" "$( same "$(res)" "$(cli repo folders hf1)" && echo 1 || echo 0 )"
check "101: and that is what was run" "$( grep -qx 'repo folders hf1 --output-format json' "$ARGLOG" && echo 1 || echo 0 )"
http GET /repositories/hf3/folders
check "102: a repo with no locations -> 200 and an empty array, not a missing result" \
    "$( [ "$HTTP_CODE" = "200" ] && [ "$(rtest '.ok == true and .result == []')" = "1" ] && echo 1 || echo 0 )"
http GET /repositories/nosuch/folders
check "103: unknown key -> 404, exit_code 5" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && [ "$(hj .ok)" = "false" ] && echo 1 || echo 0 )"
N0="$(calls)"
http GET '/repositories/a%20b/folders'
check "a key that could never be one -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
check "POST on the folders route -> 405" \
    "$( [ "$(code_of -X POST -H "Authorization: Bearer $FULL" -d '{}' "$HTTP_URL/repositories/hf1/folders")" = "405" ] && echo 1 || echo 0 )"
check "neither ran anything" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"
http GET '/repositories/hf1/folders?anything=1&tail=abc'
check "the folders route ignores a query string, as every older route does" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"

echo "=== 104-105, 121: the log, and which folder it was ==="
http GET "$LOG0"
check "104: 200, ok, exit_code 0" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .ok)" = "true" ] && [ "$(hj .exit_code)" = "0" ] && echo 1 || echo 0 )"
check "104: result is the CLI's own document" "$( same "$(res)" "$CLI_ALL" && echo 1 || echo 0 )"
check "104: all nine lines, so the comparison was not of two empty lists" "$( [ "$(rlines)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"
check "121: result.path is the path at index 0" "$( [ "$(hj .result.path)" = "$A" ] && [ "$(loc_path hf1 0)" = "$A" ] && echo 1 || echo 0 )"
check "104: the path was looked up, then read: two invocations, in that order" \
    "$( [ "$(tail -n 2 "$ARGLOG")" = "repo folders hf1 --output-format json
folder log $A -t 30 --output-format json" ] && echo 1 || echo 0 )"
http GET /repositories/hf1/folders/0/logs
check "105: .../logs is the same document" "$( [ "$HTTP_CODE" = "200" ] && same "$(res)" "$CLI_ALL" && echo 1 || echo 0 )"
http GET /repositories/hf1/folders/1/log
check "121: index 1 reads the OTHER folder, and says so" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .result.path)" = "$B" ] && echo 1 || echo 0 )"
check "121: which has never been started: no lines, still 200" "$( [ "$(rlines)" = "0" ] && echo 1 || echo 0 )"
check "a near miss is no route: .../logz" "$( [ "$(code_of -H "Authorization: Bearer $FULL" "$HTTP_URL/repositories/hf1/folders/0/logz")" = "404" ] && echo 1 || echo 0 )"
check "nor is a folder without /log" "$( [ "$(code_of -H "Authorization: Bearer $FULL" "$HTTP_URL/repositories/hf1/folders/0")" = "404" ] && echo 1 || echo 0 )"
check "POST on the log route -> 405" \
    "$( [ "$(code_of -X POST -H "Authorization: Bearer $FULL" -d '{}' "$HTTP_URL$LOG0")" = "405" ] && echo 1 || echo 0 )"

echo "=== 164: both are read routes ==="
as "$RO" GET /repositories/hf1/folders
check "164: folders with the read-only token -> 200" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
as "$RO" GET "$LOG0"
check "164: log with the read-only token -> 200, the same document" "$( [ "$HTTP_CODE" = "200" ] && same "$(res)" "$CLI_ALL" && echo 1 || echo 0 )"
N0="$(calls)"
check "164: folders with no token -> 401" "$( [ "$(code_of "$HTTP_URL/repositories/hf1/folders")" = "401" ] && echo 1 || echo 0 )"
check "164: log with no token -> 401" "$( [ "$(code_of "$HTTP_URL$LOG0")" = "401" ] && echo 1 || echo 0 )"
as "${RO}x" GET "$LOG0?bogus=1"
check "164: an unknown token is 401 before the query is even read" "$( [ "$HTTP_CODE" = "401" ] && echo 1 || echo 0 )"
check "164: and none of those ran anything" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"

echo "=== 106-107, 158: the index ==="
L0="$(logs_run)"
http GET /repositories/hf1/folders/2/log
check "106: one past the end -> 404" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .ok)" = "false" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
check "106: and it says which index of which key" "$( hj .error | grep -q "index 2 for 'hf1'" && echo 1 || echo 0 )"
http GET /repositories/hf3/folders/0/log
check "106: index 0 of a repo with no locations -> 404" "$( [ "$HTTP_CODE" = "404" ] && echo 1 || echo 0 )"
http GET /repositories/hf1/folders/99999999999999999999/log
check "106: an index far past any list -> 404" "$( [ "$HTTP_CODE" = "404" ] && echo 1 || echo 0 )"
BIGIDX="1$(printf '0%.0s' $(seq 1 5000))"
http GET "/repositories/hf1/folders/$BIGIDX/log"
check "158: 5001 digits -- more than int() will read -> still 404, not 500" "$( [ "$HTTP_CODE" = "404" ] && echo 1 || echo 0 )"
http GET /repositories/nosuch/folders/0/log
check "103: unknown key on the log route -> 404, exit_code 5" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"
check "106: no folder log was run for any of those" "$( [ "$(logs_run)" = "$L0" ] && echo 1 || echo 0 )"
N0="$(calls)"
for i in -1 01 abc 1.0 +1 0x1 %30 '1%0A' '0%20' 00; do
    http GET "/repositories/hf1/folders/$i/log"
    check "107: index '$i' -> 400" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
done
http GET '/repositories/a%20b/folders/0/log'
check "107: a bad key on the log route -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
check "107: nothing was run for a malformed index" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"

echo "=== 108-109, 166: switches are passed through ==="
http GET "$LOG0?tail=5&service=web"
check "108: 200" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
check "108: five lines, web only" "$( [ "$(rtest '(.result.lines | length) == 5 and ([.result.lines[].service] | unique) == ["web"]')" = "1" ] && echo 1 || echo 0 )"
check "108: the CLI's own answer to the same question" "$( same "$(res)" "$(cli folder log "$A" --tail 5 --service web)" && echo 1 || echo 0 )"
check "108: sent as --name=value, with the server's timeout" \
    "$( [ "$(tail -n 1 "$ARGLOG")" = "folder log $A -t 30 --tail=5 --service=web --output-format json" ] && echo 1 || echo 0 )"
http GET "$LOG0?service=web&service=worker"
check "109: service twice -> both" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rtest '([.result.lines[].service] | unique) == ["web","worker"]')" = "1" ] && [ "$(rlines)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"
http GET "$LOG0?service=worker"
check "109: one service -> only its two lines" "$( [ "$(rtest '[.result.lines[].text] == ["worker 1","worker 2"]')" = "1" ] && echo 1 || echo 0 )"
http GET "$LOG0?filter=web&service=worker&until=1s&service=web&since=1h&tail=7"
check "166: whatever order they come in, they are handed on in one order" \
    "$( [ "$(tail -n 1 "$ARGLOG")" = "folder log $A -t 30 --tail=7 --since=1h --until=1s --service=worker --service=web --filter=web --output-format json" ] && echo 1 || echo 0 )"
check "166: and that request was served" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
http GET "$LOG0?"
check "an empty query is no parameters" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"

echo "=== 110-112, 114, 161: refused by the server, and nothing run ==="
N0="$(calls)"
bad 'tail=5&tail=6'                 "110: tail twice"
bad 'since=1h&since=2h'             "110: since twice"
bad 'until=1h&until=2h'             "110: until twice"
bad 'filter=a&filter=b'             "110: filter twice"
bad 'bogus=1'                       "111: an unknown parameter"
check "111: named in the answer" "$( hj .error | grep -q 'bogus' && echo 1 || echo 0 )"
bad 'timeout=5'                     "111: the timeout is not a parameter"
bad 't=5'                           "111: nor under its short name"
bad 'output-format=text'            "111: nor is the format"
bad 'Tail=5'                        "111: names are case-sensitive"
bad '=5'                            "111: a value with no name"
bad 'tail=5&bogus=1'                "111: one unknown among valid ones"
bad 'tail=1001'                     "112: tail 1001"
bad 'tail=0'                        "112: tail 0"
bad 'tail=-1'                       "112: tail -1"
bad 'tail=abc'                      "112: tail abc"
bad 'tail='                         "112: tail empty"
bad 'tail'                          "112: tail with no value at all"
bad 'tail=1e2'                      "112: tail 1e2"
bad 'tail=%D9%A3'                   "161: tail as a digit from another script"
bad 'tail=5%0A'                     "161: tail with a trailing newline"
bad 'since=10m%0A'                  "161: since with a trailing newline"
bad 'until=2026-11-23T18:00:55Z%0A' "161: until with a trailing newline"
bad 'since=1d'                      "a unit docker does not have"
bad 'since=2026-11-23'              "a bare date"
bad 'since=2026-11-23T10:00:00'     "a time with no zone"
bad 'since='                        "since empty"
bad 'service='                      "service empty"
bad 'service=web&service='          "one empty service among real ones"
bad 'filter='                       "an empty filter is not 'no filter'"
bad 'filter'                        "nor is filter with no value at all"
bad "filter=$(printf 'a%.0s' $(seq 1 257))" "114: a filter of 257 characters"
bad 'filter=a%00b'                  "159: a NUL in the filter (not a 500)"
bad 'service=web%00'                "159: a NUL in a service name"
check "none of those ran anything: the count has not moved" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"
check "and the server is still up after all of it" "$( [ "$(code_of "$HTTP_URL/health")" = "200" ] && echo 1 || echo 0 )"
http GET "$LOG0?tail=1000"
check "112: tail 1000 is the last value accepted" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
http GET "$LOG0?tail=0003"
check "112: leading zeros are a number, as they are to the CLI" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "3" ] && echo 1 || echo 0 )"
http GET "$LOG0?filter=$(printf 'a%.0s' $(seq 1 256))"
check "114: 256 characters is accepted" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "0" ] && echo 1 || echo 0 )"
http GET "$LOG0?filter=$(printf '%%E2%%82%%AC%.0s' $(seq 1 256))"
check "114: 256 CHARACTERS -- 768 bytes of them -- is accepted too" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
http GET "$LOG0?filter=$(printf '%%E2%%82%%AC%.0s' $(seq 1 257))"
check "114: and 257 of those is not" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"

echo "=== 113, 160: a value is a value ==="
http GET "$LOG0?filter=-x"
check "113: filter=-x -> 200" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
check "113: it filtered BY -x: the one line that has it" "$( [ "$(rtest '[.result.lines[].text] == ["opt -x here"]')" = "1" ] && echo 1 || echo 0 )"
check "113: one argument, --filter=-x" "$( tail -n 1 "$ARGLOG" | grep -qF -- " --filter=-x --output-format json" && echo 1 || echo 0 )"
http GET "$LOG0?filter=--help"
check "113: filter=--help is a filter that matches nothing, not a help screen" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "0" ] && echo 1 || echo 0 )"
http GET "$LOG0?filter=web%20"
check "113: an encoded space is part of the text" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "6" ] && echo 1 || echo 0 )"
http GET "$LOG0?filter=x%0AINFO%20GET%20/forged%20-%3E%20200"
check "160: a filter with a newline in it is served (and matches nothing)" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "0" ] && echo 1 || echo 0 )"
check "160: and did not write a line of its own into the log" "$( grep -q '^INFO GET /forged' "$HTTP_LOG" && echo 0 || echo 1 )"
check "160: the newline is there, escaped, on the line that ran it" "$( grep -qF -- '--filter=x\nINFO GET /forged' "$HTTP_LOG" && echo 1 || echo 0 )"

echo "=== 115-116, 162: time values ==="
http GET "$LOG0?since=2099-01-01T00:00:00%2B02:00"
check "115: an encoded zone offset is accepted" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
check "115: and reached docker as written: nothing is newer than 2099" "$( [ "$(rlines)" = "0" ] && tail -n 1 "$ARGLOG" | grep -qF -- '--since=2099-01-01T00:00:00+02:00' && echo 1 || echo 0 )"
http GET "$LOG0?since=2020-01-01T00:00:00%2B02:00"
check "115: everything is newer than 2020" "$( [ "$(rlines)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"
N0="$(calls)"
http GET "$LOG0?since=2020-01-01T00:00:00+02:00"
check "116: the same offset sent raw -> 400" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
check "116: the answer says what to send instead" "$( hj .error | grep -q '%2B' && echo 1 || echo 0 )"
check "116: nothing was run" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"
T_LAST="$(printf '%s' "$CLI_ALL" | jq -r '.lines[-1].timestamp')"
http GET "$LOG0?since=$T_LAST"
check "a timestamp this endpoint printed is valid input, and that line comes back first" \
    "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj '.result.lines[0].timestamp')" = "$T_LAST" ] && echo 1 || echo 0 )"
http GET "$LOG0?until=1h"
check "until=1h: nothing is older than an hour" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "0" ] && echo 1 || echo 0 )"
http GET "$LOG0?since=2026-02-30T00:00:00Z"
check "162: a date that does not exist -> 400, refused by the CLI (exit_code 2), not a 500" \
    "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "2" ] && [ "$(hj .ok)" = "false" ] && echo 1 || echo 0 )"
http GET "$LOG0?until=9223372037s"
check "162: a duration docker cannot count -> 400, exit_code 2" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "2" ] && echo 1 || echo 0 )"

echo "=== 117-118: what the CLI says, as a status ==="
http GET "$LOG0?service=nosuch"
check "117: a service that is not in the project -> 404, exit_code 5" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && [ "$(hj .ok)" = "false" ] && echo 1 || echo 0 )"
check "117: and names it" "$( hj .error | grep -q "nosuch" && echo 1 || echo 0 )"
http GET "$LOG0?service=we"
check "117: a prefix of a real name is not that service" "$( [ "$HTTP_CODE" = "404" ] && echo 1 || echo 0 )"
http GET "$LOG0?service=nosuch%0Aweb"
check "117: nor is a real name on a second line -> 404, not 500" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"
http GET "$LOG0?service=--help"
check "117: service=--help is a service that does not exist" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"
http GET /repositories/hf2/folders/0/log
check "118: a folder that is not a compose project -> 409, exit_code 14" "$( [ "$HTTP_CODE" = "409" ] && [ "$(hj .exit_code)" = "14" ] && [ "$(hj .ok)" = "false" ] && echo 1 || echo 0 )"

echo "=== 163: the same trap in the older routes' patterns ==="
N0="$(calls)"
http POST /repositories/resolve -d '{"key":"hf1\n"}'
check "163: resolve with a key ending in a newline -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hf1/update -d '{"tag":"v1\n"}'
check "163: update with a tag ending in a newline -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hf1/update -d '{"commit_id":"abcdef1\n"}'
check "163: update with a commit id ending in a newline -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
check "163: none of them reached git-utils" "$( [ "$(calls)" = "$N0" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"key":"hf1"}'
check "163: the same key without it still resolves" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .result.id)" = "hf1" ] && echo 1 || echo 0 )"

echo "=== 165: the path is matched as sent ==="
# What a URL parser would quietly turn into a route. (//x/health is not among
# them only because http.server itself collapses a leading // first.)
check "165: an absolute-form target is no route: http://x/health" \
    "$( [ "$(code_of --request-target 'http://x/health' "$HTTP_URL/")" = "404" ] && echo 1 || echo 0 )"
check "165: nor is a path with a fragment: /health#x" \
    "$( [ "$(code_of --request-target '/health#x' "$HTTP_URL/")" = "404" ] && echo 1 || echo 0 )"
check "165: nor http://x/repositories/hf1/folders, token or no token" \
    "$( [ "$(code_of --request-target 'http://x/repositories/hf1/folders' -H "Authorization: Bearer $FULL" "$HTTP_URL/")" = "404" ] && echo 1 || echo 0 )"
check "165: //x/health is not /health either" "$( [ "$(code_of --path-as-is "$HTTP_URL//x/health")" = "404" ] && echo 1 || echo 0 )"
check "165: while /health itself still answers" "$( [ "$(code_of --request-target '/health' "$HTTP_URL/")" = "200" ] && echo 1 || echo 0 )"

echo "=== the request log ==="
check "the log endpoint is logged with the scope that was used" \
    "$( grep -qE "GET $LOG0 -> 200 .*scope=read\$" "$HTTP_LOG" && grep -qE "GET $LOG0 -> 200 .*scope=write\$" "$HTTP_LOG" && echo 1 || echo 0 )"
check "a request line in the log never carries the query string" "$( grep -E '^INFO (GET|POST) ' "$HTTP_LOG" | grep -q '?' && echo 0 || echo 1 )"
check "no token is in the log" "$( grep -q "${FULL:0:16}" "$HTTP_LOG" || grep -q "${RO:0:16}" "$HTTP_LOG"; [ $? -ne 0 ] && echo 1 || echo 0 )"

echo "=== 120: served while an update holds the key's lock ==="
echo 6 > "$WORK/slow"; rm -f "$WORK/started" "$WORK/done"
( curl -sk -X POST -H "Authorization: Bearer $FULL" -o /dev/null "$HTTP_URL/repositories/hf1/update" ) &
FIRST=$!
for _ in $(seq 1 50); do [ -f "$WORK/started" ] && break; sleep 0.1; done
check "fixture: an update of hf1 is running" "$( [ -f "$WORK/started" ] && [ ! -f "$WORK/done" ] && echo 1 || echo 0 )"
http GET "$LOG0"
check "120: the log of the same key -> 200, the whole document" "$( [ "$HTTP_CODE" = "200" ] && same "$(res)" "$CLI_ALL" && echo 1 || echo 0 )"
http GET /repositories/hf1/folders
check "120: and its folders -> 200" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
http POST /repositories/hf1/update
check "120: while a second update is 409 -- the lock WAS held all the while" "$( [ "$HTTP_CODE" = "409" ] && [ ! -f "$WORK/done" ] && echo 1 || echo 0 )"
wait "$FIRST"                             # by PID: the server is a job too
rm -f "$WORK/slow"
http_stop

echo "=== 167: the wall clock covers the lookup too ==="
export HTTP_TIMEOUT=1
start || { gu_total; exit 1; }
echo 14 > "$WORK/slow-folders"
L0="$(logs_run)"
T0="$(date +%s)"
http GET "$LOG0"
T1="$(date +%s)"
check "167: a repo folders that does not answer -> 504" "$( [ "$HTTP_CODE" = "504" ] && [ "$(hj .ok)" = "false" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
check "167: at HTTP_TIMEOUT + 10, not when it finally finished" "$( [ $((T1 - T0)) -ge 10 ] && [ $((T1 - T0)) -le 13 ] && echo 1 || echo 0 )"
check "167: and no folder log was run on a path nobody had" "$( [ "$(logs_run)" = "$L0" ] && echo 1 || echo 0 )"
rm -f "$WORK/slow-folders"
http_stop
export HTTP_TIMEOUT=30

echo "=== 119: served during a drain ==="
export HTTP_TIMEOUT_UPDATE=2
start || { gu_total; exit 1; }
SERVER_PID="$HTTP_PID"
echo 25 > "$WORK/slow"; rm -f "$WORK/started" "$WORK/done"
http POST /repositories/hf1/update
check "fixture: a runaway update is in flight (504)" "$( [ "$HTTP_CODE" = "504" ] && [ -f "$WORK/started" ] && echo 1 || echo 0 )"
touch "$HTTP_SRC"
for _ in $(seq 1 200); do curl -sk "$HTTP_URL/health" 2>/dev/null | grep -q '"draining": true' && break; sleep 0.1; done
http POST /repositories/resolve -d '{"key":"hf1"}'
check "fixture: the drain is on -- a POST is refused with 503" "$( [ "$HTTP_CODE" = "503" ] && [ ! -f "$WORK/done" ] && echo 1 || echo 0 )"
http GET "$LOG0?tail=5&service=web"
check "119: the log endpoint is served during the drain" "$( [ "$HTTP_CODE" = "200" ] && [ "$(rlines)" = "5" ] && echo 1 || echo 0 )"
http GET /repositories/hf1/folders
check "119: and so is the folders endpoint" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj '.result | length')" = "2" ] && echo 1 || echo 0 )"
check "119: the drain was still on when they were answered" "$( kill -0 "$SERVER_PID" 2>/dev/null && [ ! -f "$WORK/done" ] && echo 1 || echo 0 )"
wait "$SERVER_PID"; SERVER_RC=$?
check "119: and the server then restarted as it should (exit 3)" "$( [ "$SERVER_RC" -eq 3 ] && echo 1 || echo 0 )"
HTTP_PID=""
check "py_compile clean" "$( python3 -m py_compile "$HTTP_SRC" 2>/dev/null && echo 1 || echo 0 )"

gu_total
