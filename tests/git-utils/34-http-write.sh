#!/usr/bin/env bash
# Fix 50-05 Phase 6: the HTTP service's write side -- update and redeploy,
# the per-key lock, the wall clocks, and the self-restart drain.
#
# Three properties carry the design and each is asserted directly, not by
# proxy. A subprocess that outlives its request is STILL RUNNING after the
# 504 (kill -0 on it); the key's lock is released by whoever sees the end,
# not by the handler that answered; and the drain exits only after that
# background work has finished, which is measured against the marker the
# work itself writes.
#
# The slow git-utils is a shim in front of the harness copy that sleeps on
# `repo update` and writes started/done markers around the real run.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-http-write
git_global_setup
trap 'http_stop; kill $(jobs -p) 2>/dev/null' EXIT

export HTTP_TOKEN="fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
export HTTP_TIMEOUT=30 HTTP_TIMEOUT_UPDATE=30 HTTP_TIMEOUT_REDEPLOY=30
unset HTTP_TLS_CERTIFICATE HTTP_TLS_CERTIFICATE_KEY

# the suite touches server.py for the restart cases, so it runs a copy
cp "$HTTP_SRC" "$WORK/server.py"; HTTP_SRC="$WORK/server.py"

head_of() { git -C "$1" rev-parse HEAD; }
pin()     { jq -r --arg k "$1" '.repositories[$k].pinned_ref // "<absent>"' "$(store)"; }
A="$WORK/a"; B="$WORK/b"; PUB="$WORK/pub"

echo "=== fixtures ==="
make_repo 1 hw1 hworg hwrepo
printf 'one\n' > "$WORK/seed1/f"; push_seed 1
run 0 "add hw1" repo add hworg/hwrepo/main -n hw1
run 0 "clone A" repo clone hw1 "$A"
run 0 "clone B" repo clone hw1 "$B"
make_repo 2 hw2 hworg hwrepo2
printf 'x\n' > "$WORK/seed2/f"; push_seed 2
run 0 "add hw2" repo add hworg/hwrepo2/main -n hw2
run 0 "clone C" repo clone hw2 "$WORK/c"
git clone -q "$WORK/bare1.git" "$PUB"
( cd "$PUB" && git config user.email t@t && git config user.name t )
publish() { echo "$1" >> "$PUB/f"; ( cd "$PUB" && git add -A && git commit -qm "$1" && git push -q origin main ); }
tag_at()  { ( cd "$PUB" && git tag -a "$1" -m "$1" "${2:-HEAD}" && git push -q origin "refs/tags/$1" ); }
publish two;   C2="$(git -C "$PUB" rev-parse HEAD)"; tag_at v2 "$C2"
publish three; C3="$(git -C "$PUB" rev-parse HEAD)"
( cd "$PUB" && git checkout -q -b side "$C2" && echo s > g && git add g && git commit -qm side && git push -q origin side && git checkout -q main )
SIDE="$(git -C "$PUB" rev-parse side)"

http_start || { gu_total; exit 1; }

echo "=== 90-92: update with commit_id / tag, both spellings ==="
http POST /repositories/hw1/update -d "{\"commit_id\":\"$C2\"}"
check "90: 200, exit_code 0" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "0" ] && echo 1 || echo 0 )"
check "90: both locations at C2" "$( [ "$(head_of "$A")" = "$C2" ] && [ "$(head_of "$B")" = "$C2" ] && echo 1 || echo 0 )"
check "90: pinned to the sha" "$( [ "$(pin hw1)" = "$C2" ] && echo 1 || echo 0 )"
check "90: result is the fan-out document" "$( [ "$(hj '.result.locations | length')" = "2" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"tag":"v2"}'
check "91: tag, already there -> 200 exit_code 22" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "22" ] && echo 1 || echo 0 )"
check "91: pin is now the tag" "$( [ "$(pin hw1)" = "v2" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d "{\"commit-id\":\"$C3\"}"
check "92: commit-id spelling accepted" "$( [ "$HTTP_CODE" = "200" ] && [ "$(head_of "$A")" = "$C3" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d "{\"commit_id\":\"${C2:0:7}\"}"
check "a 7-character short sha is accepted" "$( [ "$HTTP_CODE" = "200" ] && [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"

echo "=== 89: an empty body honours the pin ==="
publish four; C4="$(git -C "$PUB" rev-parse HEAD)"
http POST /repositories/hw1/update
check "89: 200 with exit_code 22 -- the pin held while origin moved to C4" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "22" ] && echo 1 || echo 0 )"
check "89: A still at the pin" "$( [ "$(head_of "$A")" = "${C2}" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{}'
check "89: {} is the same as no body" "$( [ "$(hj .exit_code)" = "22" ] && echo 1 || echo 0 )"

echo "=== 94: latest releases the pin ==="
http POST /repositories/hw1/update -d '{"latest":true}'
check "94: 200, exit_code 0, at C4" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "0" ] && [ "$(head_of "$A")" = "$C4" ] && echo 1 || echo 0 )"
check "94: pin cleared" "$( [ "$(pin hw1)" = "<absent>" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"latest":false}'
check "latest: false -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"latest":"yes"}'
check "latest: \"yes\" -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"

echo "=== 93/95: body validation never reaches an argv ==="
http POST /repositories/hw1/update -d '{"commit_id":"'"$C2"'","tag":"v2"}'
check "93: commit_id and tag -> 400" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"commit_id":"'"$C2"'","commit-id":"'"$C2"'"}'
check "both spellings -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"tag":"v2","latest":true}'
check "tag and latest -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"tag":"-rf"}'
check "95: tag -rf -> 400" "$( [ "$HTTP_CODE" = "400" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"tag":"a b"}'
check "tag with a space -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"commit_id":"ABCDEF1"}'
check "uppercase hex -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"commit_id":"abc"}'
check "6-char sha -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"commit_id":123}'
check "a number -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
http POST '/repositories/bad%20key/update'
check "bad key -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
check "A untouched by all of that" "$( [ "$(head_of "$A")" = "$C4" ] && echo 1 || echo 0 )"

echo "=== 96/97: a ref git-utils refuses is a document with a failed location ==="
# repo update is a fan-out: a bad ref fails its LOCATION (2 or 5) and the
# run aggregates to 3 -- with a document. So this is a 200 whose exit_code
# is 3 and whose location statuses say why: the CD service reads exit_code.
http POST /repositories/hw1/update -d "{\"commit_id\":\"$SIDE\"}"
check "96: off-branch ref -> 200, exit_code 3" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "3" ] && echo 1 || echo 0 )"
check "96: each location reports 2" "$( [ "$(hj '[.result.locations[].status.code] | unique | .[0]')" = "2" ] && echo 1 || echo 0 )"
check "96: no pin written" "$( [ "$(pin hw1)" = "<absent>" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update -d '{"tag":"nope"}'
check "97: unknown ref -> 200, exit_code 3, locations 5" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "3" ] && [ "$(hj '[.result.locations[].status.code] | unique | .[0]')" = "5" ] && echo 1 || echo 0 )"
http POST /repositories/unknown/update
check "unknown KEY -> 404, exit_code 5 -- no document" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"

echo "=== 98/99: up to date, and one failed location ==="
http POST /repositories/hw1/update
check "98: 200, exit_code 22" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "22" ] && echo 1 || echo 0 )"
rm -rf "$B/.git"
http POST /repositories/hw1/update -d '{"tag":"v2"}'
check "99: 200, exit_code 3" "$( [ "$HTTP_CODE" = "200" ] && [ "$(hj .exit_code)" = "3" ] && echo 1 || echo 0 )"
loc_status() { printf '%s' "$HTTP_BODY" | jq -r --arg p "$1" '.result.locations[] | select(.path == $p) | .status.status'; }
check "99: A reported Ok" "$( [ "$(loc_status "$A")" = "Ok" ] && echo 1 || echo 0 )"
check "99: B reported Failed" "$( [ "$(loc_status "$B")" = "Failed" ] && echo 1 || echo 0 )"
rm -rf "$B"; run 0 "prune B" repo validate hw1 --fix

echo "=== 100-102: redeploy ==="
http POST /repositories/hw1/redeploy
check "101: a plain checkout is every-location-skipped -> 409, exit_code 14" "$( [ "$HTTP_CODE" = "409" ] && [ "$(hj .exit_code)" = "14" ] && echo 1 || echo 0 )"
check "101: and the document still travels" "$( [ "$(hj '.result.locations | length')" = "1" ] && [ "$(hj .ok)" = "true" ] && echo 1 || echo 0 )"
http POST /repositories/unknown/redeploy
check "unknown key -> 404" "$( [ "$HTTP_CODE" = "404" ] && [ "$(hj .exit_code)" = "5" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/redeploy -d '{"pull_images":"yes"}'
check "pull_images must be a boolean -> 400" "$( [ "$HTTP_CODE" = "400" ] && echo 1 || echo 0 )"
# what redeploy is asked to run, through the argv shim
SHIM="$WORK/shim"; ARGLOG="$WORK/argv.log"
cat > "$SHIM" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ARGLOG"
if [ "\$1 \$2" = "repo update" ] && [ -f "$WORK/slow" ]; then
    : > "$WORK/started"; sleep "\$(cat "$WORK/slow")"; : > "$WORK/done"
fi
exec bash "$GU" "\$@"
EOF
chmod +x "$SHIM"
http_stop; GU_REAL="$GU"; GU="$SHIM"; http_start || { gu_total; exit 1; }; GU="$GU_REAL"
: > "$ARGLOG"
http POST /repositories/hw1/redeploy -d '{"pull_images":true}'
check "100: -i passed, with -t from HTTP_TIMEOUT_REDEPLOY" "$( grep -q '^repo redeploy hw1 -t 30 -i --output-format json$' "$ARGLOG" && echo 1 || echo 0 )"
check "and repo folders was asked for the count first" "$( grep -q '^repo folders hw1$' "$ARGLOG" && echo 1 || echo 0 )"
: > "$ARGLOG"
http POST /repositories/hw1/redeploy -d '{"pull-images":false}'
check "pull-images false: no -i" "$( grep -q '^repo redeploy hw1 -t 30 --output-format json$' "$ARGLOG" && echo 1 || echo 0 )"
: > "$ARGLOG"
http POST /repositories/hw1/update
check "update passes no -t" "$( grep -q '^repo update hw1 --output-format json$' "$ARGLOG" && echo 1 || echo 0 )"

echo "=== 105-108: the per-key lock ==="
echo 6 > "$WORK/slow"; rm -f "$WORK/started" "$WORK/done"
( curl -sk -X POST -H "Authorization: Bearer $HTTP_TOKEN" -o "$WORK/first.json" -w '%{http_code}' "$HTTP_URL/repositories/hw1/update" > "$WORK/first.code" ) &
FIRST=$!
for i in $(seq 1 30); do [ -f "$WORK/started" ] && break; sleep 0.1; done
check "fixture: the first update is running" "$( [ -f "$WORK/started" ] && echo 1 || echo 0 )"
T0="$(date +%s%N)"
http POST /repositories/hw1/update
T1="$(date +%s%N)"
check "105: second update for the same key -> 409" "$( [ "$HTTP_CODE" = "409" ] && [ "$(hj .exit_code)" = "null" ] && echo 1 || echo 0 )"
check "105: immediately -- not after the first finished" "$( [ $(( (T1 - T0) / 1000000 )) -lt 2000 ] && echo 1 || echo 0 )"
check "105: error names the key" "$( hj .error | grep -q "'hw1'" && echo 1 || echo 0 )"
http POST /repositories/hw1/redeploy
check "106: redeploy for the same key -> 409" "$( [ "$HTTP_CODE" = "409" ] && echo 1 || echo 0 )"
http POST /repositories/hw2/update
check "107: an update for ANOTHER key runs" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
http GET /repositories/hw1
check "108: GET during the update is served" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
wait "$FIRST"
check "the first update completed normally" "$( [ "$(cat "$WORK/first.code")" = "200" ] && echo 1 || echo 0 )"
http POST /repositories/hw1/update
check "and the lock was released" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"

echo "=== 109-111: the wall clock bounds the response, never the work ==="
http_stop; export HTTP_TIMEOUT_UPDATE=2; GU="$SHIM"; http_start || { gu_total; exit 1; }; GU="$GU_REAL"
echo 8 > "$WORK/slow"; rm -f "$WORK/started" "$WORK/done"
T0="$(date +%s)"
http POST /repositories/hw1/update
T1="$(date +%s)"
check "109: 504" "$( [ "$HTTP_CODE" = "504" ] && echo 1 || echo 0 )"
check "109: exit_code null, ok false" "$( [ "$(hj .exit_code)" = "null" ] && [ "$(hj .ok)" = "false" ] && echo 1 || echo 0 )"
check "109: answered at the wall clock, not at the end of the work" "$( [ $((T1 - T0)) -lt 6 ] && echo 1 || echo 0 )"
check "109: the subprocess is STILL RUNNING" "$( [ -f "$WORK/started" ] && [ ! -f "$WORK/done" ] && pgrep -f "sleep 8" >/dev/null && echo 1 || echo 0 )"
http POST /repositories/hw1/update
check "110: update meanwhile -> 409: the lock is held by the runaway" "$( [ "$HTTP_CODE" = "409" ] && echo 1 || echo 0 )"
http GET /repositories/hw1
check "110: GET works meanwhile" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
# `done` marks the end of the shim's sleep, not of the real git-utils run
# that follows it -- so the thing to wait for is the reaper's own log line,
# which is written only when the subprocess has actually exited. Under full
# gate load the real update can take several seconds after the marker.
for i in $(seq 1 600); do grep -q 'finished after' "$HTTP_LOG" && break; sleep 0.1; done
check "the work finished on its own" "$( [ -f "$WORK/done" ] && echo 1 || echo 0 )"
check "and was logged as finished by the reaper" "$( grep -q 'finished after' "$HTTP_LOG" && echo 1 || echo 0 )"
rm -f "$WORK/slow"
http POST /repositories/hw1/update
check "111: lock released by the reaper; the next update runs" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"

echo "=== 113-115: the self-restart drain ==="
http_stop; export HTTP_TIMEOUT_UPDATE=2; GU="$SHIM"; http_start || { gu_total; exit 1; }; GU="$GU_REAL"
SERVER_PID="$HTTP_PID"
echo 25 > "$WORK/slow"; rm -f "$WORK/started" "$WORK/done"
http POST /repositories/hw1/update
check "fixture: a runaway update is in flight (504)" "$( [ "$HTTP_CODE" = "504" ] && [ -f "$WORK/started" ] && echo 1 || echo 0 )"
touch "$HTTP_SRC"
T_TOUCH="$(date +%s)"
sleep 3
check "113: not on the first change -- still alive 3s after the touch" "$( kill -0 "$SERVER_PID" 2>/dev/null && echo 1 || echo 0 )"
# the watcher polls every 5s and wants 5s of quiet: draining begins within ~15s
for i in $(seq 1 200); do curl -sk "$HTTP_URL/health" 2>/dev/null | grep -q '"draining": true' && break; sleep 0.1; done
check "115: /health reports draining: true" "$( curl -sk "$HTTP_URL/health" | jq -e '.result.draining == true' >/dev/null && echo 1 || echo 0 )"
http POST /repositories/hw2/update
check "114: a new POST during the drain -> 503" "$( [ "$HTTP_CODE" = "503" ] && echo 1 || echo 0 )"
http POST /repositories/resolve -d '{"key":"hw2"}'
check "114: resolve is a POST too -> 503" "$( [ "$HTTP_CODE" = "503" ] && echo 1 || echo 0 )"
http GET /repositories/hw2
check "114: GETs are still served" "$( [ "$HTTP_CODE" = "200" ] && echo 1 || echo 0 )"
check "114: the server has NOT exited while the runaway runs" "$( kill -0 "$SERVER_PID" 2>/dev/null && [ ! -f "$WORK/done" ] && echo 1 || echo 0 )"
wait "$SERVER_PID"; SERVER_RC=$?
T_EXIT="$(date +%s)"
check "113: exited with code 3" "$( [ "$SERVER_RC" -eq 3 ] && echo 1 || echo 0 )"
check "114: only after the background work finished" "$( [ -f "$WORK/done" ] && [ "$(stat -c %Y "$WORK/done")" -le "$T_EXIT" ] && echo 1 || echo 0 )"
check "113: and not before the quiet period (>= 10s after the touch)" "$( [ $((T_EXIT - T_TOUCH)) -ge 10 ] && echo 1 || echo 0 )"
check "the log tells the story" "$( grep -q 'changed; restarting' "$HTTP_LOG" && grep -q 'draining' "$HTTP_LOG" && grep -q 'idle; exiting 3' "$HTTP_LOG" && echo 1 || echo 0 )"
HTTP_PID=""

gu_total
