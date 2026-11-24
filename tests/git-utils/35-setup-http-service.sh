#!/usr/bin/env bash
# Fix 50-05 Phase 7: `setup` and the HTTP service -- .env, certificates, the
# unit lifecycle, and HTTP_SERVICE as the switch.
#
# The only suite that touches systemd, and it removes what it installs. It
# needs passwordless sudo and a real systemd, so it runs on the lab VM; on
# any other host it skips itself out loud rather than passing vacuously.
#
# The unit installed here points at a copy of server.py under $WORK and at
# the harness copy of git-utils, exactly as it would on a host, so `systemctl
# is-active` and a restart after a source change are observed, not assumed.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-setup-http
git_global_setup

UNIT=git-utils-http
UNIT_PATH="/etc/systemd/system/$UNIT.service"
ENV="$HOME/.config/git-utils/service/.env"
CERT="$HOME/.config/git-utils/service/certs/default_cert.pem"
KEY="$HOME/.config/git-utils/service/certs/default_cert.key"
URL="https://127.0.0.1:4000"

if ! command -v systemctl >/dev/null 2>&1 || ! sudo -n true 2>/dev/null; then
    skip "the whole suite" "needs systemd and passwordless sudo -- run it on the lab VM"
    gu_total; exit 0
fi

cleanup() {
    sudo systemctl disable --now "$UNIT" >/dev/null 2>&1 || true
    sudo rm -f "$UNIT_PATH"; sudo systemctl daemon-reload
    # this trap replaces the harness's own, so the sbin guard is called here
    sbin_restore
}
trap cleanup EXIT
cleanup                                        # a leftover from an earlier failed run

# the unit runs the SERVER beside the script under test, as it would on a host
mkdir -p "$WORK/git-utils-http"
cp "$HTTP_SRC" "$WORK/git-utils-http/server.py"
cp "$(dirname "$HTTP_SRC")/$UNIT.service" "$WORK/git-utils-http/"

env_val()  { sed -n "s/^$1=//p" "$ENV" | tail -n1; }
set_env()  { sed -i "s|^$1=.*|$1=$2|" "$ENV"; }
active()   { systemctl is-active --quiet "$UNIT"; }
unit_pid() { systemctl show -p MainPID --value "$UNIT"; }
health()   { curl -sk -m 5 -o /dev/null -w '%{http_code}' "$1/health"; }
wait_active() { local i; for i in $(seq 1 50); do active && [ "$(health "$URL")" = "200" ] && return 0; sleep 0.2; done; return 1; }

echo "=== 60: under the harness seed, setup installs nothing ==="
run 0 "setup with HTTP_SERVICE=no seeded" setup
check "no unit file" "$( [ ! -e "$UNIT_PATH" ] && echo 1 || echo 0 )"
check "said so" "$( printf '%s' "$LAST_OUT" | grep -q 'not installed; nothing to remove' && echo 1 || echo 0 )"

echo "=== 48: first run on a fresh host ==="
rm -f "$ENV"
run 0 "setup with no .env" setup
check ".env created, mode 600" "$( [ "$(stat -c %a "$ENV")" = "600" ] && echo 1 || echo 0 )"
check "HTTP_SERVICE=yes by default" "$( [ "$(env_val HTTP_SERVICE)" = "yes" ] && echo 1 || echo 0 )"
check "a 64-hex token" "$( env_val HTTP_TOKEN | grep -qE '^[0-9a-f]{64}$' && echo 1 || echo 0 )"
check "defaults for port and timeout" "$( [ "$(env_val HTTP_PORT)" = "4000" ] && [ "$(env_val HTTP_TIMEOUT)" = "180" ] && echo 1 || echo 0 )"
check "comments only on their own lines" "$( grep -E '^[A-Z_]+=.*#' "$ENV" | grep -q . && echo 0 || echo 1 )"
# fix 50-06: the read-only token is offered, never generated
check "99: a fresh .env has the read-only token line, EMPTY" "$( [ "$(grep -c '^HTTP_TOKEN_READONLY=$' "$ENV")" = "1" ] && echo 1 || echo 0 )"
check "99: and a comment saying how to make one" "$( grep -q '^# *openssl rand -hex 32$' "$ENV" && echo 1 || echo 0 )"
check "99: only ONE token was generated and printed" "$( [ "$(grep -cE '^  [0-9a-f]{64}$' <<< "$LAST_OUT")" = "1" ] && echo 1 || echo 0 )"
check "certificate pair generated, key 600" "$( [ -f "$CERT" ] && [ "$(stat -c %a "$KEY")" = "600" ] && echo 1 || echo 0 )"
TOKEN="$(env_val HTTP_TOKEN)"
check "token printed once, on this run" "$( printf '%s' "$LAST_OUT" | grep -q "^  $TOKEN$" && echo 1 || echo 0 )"
FP_PRINTED="$(printf '%s' "$LAST_OUT" | grep -A1 'fingerprint' | tail -n1 | tr -d ' ')"
check "fingerprint printed" "$( printf '%s' "$FP_PRINTED" | grep -qE '^([0-9A-F]{2}:){31}[0-9A-F]{2}$' && echo 1 || echo 0 )"
check "unit file written" "$( [ -f "$UNIT_PATH" ] && echo 1 || echo 0 )"
check "enabled" "$( systemctl is-enabled --quiet "$UNIT" && echo 1 || echo 0 )"
check "active and answering /health over TLS" "$( wait_active && echo 1 || echo 0 )"
check "64: StartLimitIntervalSec is in [Unit]" \
    "$( awk '/^\[Unit\]/{s=1} /^\[Service\]/{s=2} /^StartLimitIntervalSec=/{print s}' "$UNIT_PATH" | grep -qx 1 && echo 1 || echo 0 )"
check "systemd-analyze verify is clean on the installed unit" "$( [ -z "$(systemd-analyze verify "$UNIT_PATH" 2>&1)" ] && echo 1 || echo 0 )"
check "runs as this user" "$( grep -q "^User=$(id -un)$" "$UNIT_PATH" && echo 1 || echo 0 )"
check "GIT_UTILS points at the script setup ran from" "$( grep -q "^Environment=GIT_UTILS=$GU$" "$UNIT_PATH" && echo 1 || echo 0 )"
check "EnvironmentFile is this .env" "$( grep -q "^EnvironmentFile=$ENV$" "$UNIT_PATH" && echo 1 || echo 0 )"
check "72: the fingerprint on the wire is the one setup printed" \
    "$( [ "$(openssl s_client -connect 127.0.0.1:4000 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 | sed 's/^.*=//')" = "$FP_PRINTED" ] && echo 1 || echo 0 )"

echo "=== 66/67: the certificate ==="
SAN="$(openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null)"
check "66: SAN carries the FQDN" "$( printf '%s' "$SAN" | grep -q "DNS:$(hostname -f)" && echo 1 || echo 0 )"
if ip route get 1.1.1.1 >/dev/null 2>&1; then
    check "66: and the LAN address, since a route exists" "$( printf '%s' "$SAN" | grep -q "IP Address:$(ip route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -n1)" && echo 1 || echo 0 )"
else
    check "66: no IP without a route" "$( printf '%s' "$SAN" | grep -q 'IP Address' && echo 0 || echo 1 )"
fi
END_YEAR="$(openssl x509 -in "$CERT" -noout -enddate | sed 's/.*\([0-9]\{4\}\) GMT/\1/')"
check "67: valid for 25 years" "$( [ "$END_YEAR" -ge $(( $(date +%Y) + 24 )) ] && echo 1 || echo 0 )"

echo "=== 49: second run ==="
SUM="$(md5sum < "$ENV")"; PID1="$(unit_pid)"
run 0 "setup again" setup
check ".env untouched" "$( [ "$(md5sum < "$ENV")" = "$SUM" ] && echo 1 || echo 0 )"
check "token NOT reprinted" "$( printf '%s' "$LAST_OUT" | grep -q "$TOKEN" && echo 0 || echo 1 )"
check "fingerprint printed again" "$( printf '%s' "$LAST_OUT" | grep -q "$FP_PRINTED" && echo 1 || echo 0 )"
check "unit restarted: new main PID" "$( wait_active && [ "$(unit_pid)" != "$PID1" ] && echo 1 || echo 0 )"

echo "=== 50/57/58/51: an invalid .env leaves the running unit alone ==="
PID1="$(unit_pid)"
set_env HTTP_PORT 70000
run 1 "50: bad port -> 1" setup
check "50: names HTTP_PORT and the file" "$( printf '%s' "$LAST_ERR" | grep -q 'HTTP_PORT' && printf '%s' "$LAST_ERR" | grep -q "$ENV" && echo 1 || echo 0 )"
set_env HTTP_PORT 4000
set_env HTTP_SERVICE Yes
run 1 "57: HTTP_SERVICE=Yes -> 1" setup
check "57: names HTTP_SERVICE" "$( printf '%s' "$LAST_ERR" | grep -q 'HTTP_SERVICE' && echo 1 || echo 0 )"
set_env HTTP_SERVICE maybe
run 1 "57: HTTP_SERVICE=maybe -> 1" setup
set_env HTTP_SERVICE yes
set_env HTTP_TOKEN ''
SUM="$(md5sum < "$ENV")"
run 1 "58: empty token -> 1" setup
check "58: hint names openssl rand" "$( printf '%s' "$LAST_ERR" | grep -q 'openssl rand -hex 32' && echo 1 || echo 0 )"
check "58: file not rewritten" "$( [ "$(md5sum < "$ENV")" = "$SUM" ] && echo 1 || echo 0 )"
set_env HTTP_TOKEN "$TOKEN"
set_env HTTP_TLS_CERTIFICATE_KEY ''
run 1 "51: one TLS variable -> 1" setup
check "51: names both variables" "$( printf '%s' "$LAST_ERR" | grep -q 'both be set or both be empty' && echo 1 || echo 0 )"
set_env HTTP_TLS_CERTIFICATE_KEY "$KEY"
set_env HTTP_TIMEOUT soon
run 1 "non-numeric timeout -> 1" setup
set_env HTTP_TIMEOUT 180
check "the unit was never touched: same PID, still active" "$( active && [ "$(unit_pid)" = "$PID1" ] && echo 1 || echo 0 )"

echo "=== 96/97/100 (fix 50-06): the read-only token ==="
RO="aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffff0000000011111111"
code_as() { curl -sk -m 10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "${@:2}"; }
PID1="$(unit_pid)"
set_env HTTP_TOKEN_READONLY short
run 1 "96: read-only token shorter than 32 -> 1" setup
check "96: names the variable and the file" \
    "$( printf '%s' "$LAST_ERR" | grep -q 'HTTP_TOKEN_READONLY' && printf '%s' "$LAST_ERR" | grep -q "$ENV" && echo 1 || echo 0 )"
set_env HTTP_TOKEN_READONLY "$TOKEN"
run 1 "97: read-only token equal to the full token -> 1" setup
check "97: says they must differ" "$( printf '%s' "$LAST_ERR" | grep -q 'must differ from HTTP_TOKEN' && echo 1 || echo 0 )"
check "97: and does not print the token while saying so" "$( printf '%s%s' "$LAST_ERR" "$LAST_OUT" | grep -q "$TOKEN" && echo 0 || echo 1 )"
check "96/97: the unit was never touched: same PID, still active" "$( active && [ "$(unit_pid)" = "$PID1" ] && echo 1 || echo 0 )"
set_env HTTP_TOKEN_READONLY "$RO"
run 0 "a valid read-only token -> 0" setup
check "the unit restarted with it" "$( wait_active && [ "$(unit_pid)" != "$PID1" ] && echo 1 || echo 0 )"
# Through the real unit, where the token arrives by EnvironmentFile=. A write
# route is asked on purpose: 403 is decided before anything is run, so it
# shows the token was recognised without needing a store in the unit's home.
check "the service knows it: 403 on a write route" \
    "$( [ "$(code_as "$RO" -X POST -d '{}' "$URL/repositories/x/update")" = "403" ] && echo 1 || echo 0 )"
check "and still answers 401 to a token it does not know" \
    "$( [ "$(code_as "${RO}x" -X POST -d '{}' "$URL/repositories/x/update")" = "401" ] && echo 1 || echo 0 )"
check "the read-only token was not printed" "$( printf '%s' "$LAST_OUT" | grep -q "$RO" && echo 0 || echo 1 )"
# 100: an .env from before the variable existed has no such line at all.
sed -i '/^HTTP_TOKEN_READONLY=/d' "$ENV"
SUM="$(md5sum < "$ENV")"
run 0 "100: an .env without the line -> 0" setup
check "100: the file is not rewritten -- the line is not added back" \
    "$( [ "$(md5sum < "$ENV")" = "$SUM" ] && ! grep -q 'HTTP_TOKEN_READONLY' "$ENV" && echo 1 || echo 0 )"
check "100: the service starts" "$( wait_active && echo 1 || echo 0 )"
check "100: and has no read-only access: the old token is 401, not 403" \
    "$( [ "$(code_as "$RO" -X POST -d '{}' "$URL/repositories/x/update")" = "401" ] && echo 1 || echo 0 )"

echo "=== 52: both TLS variables empty is plain http ==="
set_env HTTP_TLS_CERTIFICATE ''
set_env HTTP_TLS_CERTIFICATE_KEY ''
run 0 "setup -> plain" setup
check "says TLS is off" "$( printf '%s' "$LAST_OUT" | grep -q 'TLS is off' && echo 1 || echo 0 )"
check "answers on http://" "$( sleep 1; [ "$(health http://127.0.0.1:4000)" = "200" ] && echo 1 || echo 0 )"
set_env HTTP_TLS_CERTIFICATE "$CERT"
set_env HTTP_TLS_CERTIFICATE_KEY "$KEY"
run 0 "setup -> https again" setup
check "answers on https://" "$( wait_active && echo 1 || echo 0 )"

echo "=== 61: certs deleted, re-run: a new pair and a new fingerprint ==="
rm -rf "$(dirname "$CERT")"
run 0 "setup regenerates" setup
FP2="$(printf '%s' "$LAST_OUT" | grep -A1 'fingerprint' | tail -n1 | tr -d ' ')"
check "new pair exists" "$( [ -f "$CERT" ] && [ -f "$KEY" ] && echo 1 || echo 0 )"
check "fingerprint changed" "$( [ -n "$FP2" ] && [ "$FP2" != "$FP_PRINTED" ] && echo 1 || echo 0 )"
check "and is what is now on the wire" "$( wait_active && [ "$(openssl s_client -connect 127.0.0.1:4000 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 | sed 's/^.*=//')" = "$FP2" ] && echo 1 || echo 0 )"

echo "=== 59: .env values are data -- quotes stripped, nothing executed ==="
set_env HTTP_BIND '"127.0.0.1"'
printf 'HTTP_JUNK=$(touch %s/pwned)\n' "$WORK" >> "$ENV"
run 0 "setup with a quoted bind and a hostile value" setup
check "nothing executed" "$( [ ! -e "$WORK/pwned" ] && echo 1 || echo 0 )"
check "bound to 127.0.0.1 -- the quotes were stripped by systemd and setup alike" \
    "$( wait_active && ss -ltn 2>/dev/null | grep -q '127.0.0.1:4000' && echo 1 || echo 0 )"
sed -i '/^HTTP_JUNK=/d' "$ENV"; set_env HTTP_BIND 0.0.0.0

echo "=== 65: not in the docker group is a warning ==="
mkdir -p "$WORK/bin"
printf '#!/usr/bin/env bash\nout="$(/usr/bin/id "$@")"\ncase " $* " in *" -nG "*) out="${out//docker/}" ;; esac\nprintf "%%s\\n" "$out"\n' > "$WORK/bin/id"; chmod +x "$WORK/bin/id"
out="$(cd "$WORK" && PATH="$WORK/bin:$PATH" bash "$GU" setup </dev/null 2>&1)"; rc=$?
check "setup still succeeds" "$( [ "$rc" -eq 0 ] && echo 1 || echo 0 )"
check "warns about the docker group" "$( printf '%s' "$out" | grep -q 'not in the docker group' && echo 1 || echo 0 )"

echo "=== 62/63: a host without systemd, and one without python3 ==="
# a PATH with everything except the one command, so the absence is real
nobin() { local skip="$1" d="$WORK/nobin-$1" f; rm -rf "$d"; mkdir -p "$d"
    for f in /usr/local/bin/* /usr/bin/* /bin/*; do [ -x "$f" ] || continue
        [ "$(basename "$f")" = "$skip" ] && continue; ln -sf "$f" "$d/$(basename "$f")" 2>/dev/null; done
    printf '%s' "$d"; }
NOSYSTEMD="$(nobin systemctl)"
PID1="$(unit_pid)"
out="$(cd "$WORK" && PATH="$NOSYSTEMD" bash "$GU" setup </dev/null 2>&1)"; rc=$?
check "62: no systemctl -> exit 0" "$( [ "$rc" -eq 0 ] && echo 1 || echo 0 )"
check "62: warns that the service is skipped" "$( printf '%s' "$out" | grep -q 'systemd is not available' && echo 1 || echo 0 )"
check "62: the real unit untouched" "$( [ "$(unit_pid)" = "$PID1" ] && echo 1 || echo 0 )"
NOPY="$(nobin python3)"
out="$(cd "$WORK" && PATH="$NOPY" bash "$GU" setup </dev/null 2>&1)"; rc=$?
check "63: no python3 -> exit 1" "$( [ "$rc" -eq 1 ] && echo 1 || echo 0 )"
check "63: the apt hint names python3" "$( printf '%s' "$out" | grep -q 'apt install.*python3' && echo 1 || echo 0 )"

echo "=== 116: the unit is restarted by systemd after its source changes ==="
PID1="$(unit_pid)"
sleep 1; touch "$WORK/git-utils-http/server.py"
# watcher: 5s poll + 5s quiet; then exit 3; then RestartSec=10s
restarted=0
for i in $(seq 1 200); do
    p="$(unit_pid)"
    if [ "$p" != "$PID1" ] && [ "$p" != "0" ] && active; then restarted=1; break; fi
    sleep 0.25
done
check "116: a new main PID, active again" "$( [ "$restarted" -eq 1 ] && echo 1 || echo 0 )"
check "116: the journal shows the exit 3 and the restart" \
    "$( journalctl -u "$UNIT" --since '2 min ago' --no-pager 2>/dev/null | grep -q 'idle; exiting 3' && echo 1 || echo 0 )"
# is-active turns true when the process starts, a beat before it has bound
# its socket -- so poll, as wait_active does, rather than ask once
check "116: /health answers from the new process" "$( wait_active && echo 1 || echo 0 )"

echo "=== 55/54: HTTP_SERVICE=no removes the unit and checks nothing else ==="
set_env HTTP_SERVICE no
set_env HTTP_PORT 70000                          # broken on purpose
SUM_ENV="$(md5sum < "$ENV")"; SUM_CERT="$(md5sum < "$CERT")"
run 0 "55: no with a bad port -> 0" setup
check "55: unit removed" "$( [ ! -e "$UNIT_PATH" ] && ! active && echo 1 || echo 0 )"
check "55: not enabled any more" "$( systemctl is-enabled --quiet "$UNIT" 2>/dev/null && echo 0 || echo 1 )"
check "53: .env and certificate untouched" "$( [ "$(md5sum < "$ENV")" = "$SUM_ENV" ] && [ "$(md5sum < "$CERT")" = "$SUM_CERT" ] && echo 1 || echo 0 )"
run 0 "54: no, never installed -> 0" setup
check "54: says there is nothing to remove" "$( printf '%s' "$LAST_OUT" | grep -q 'not installed; nothing to remove' && echo 1 || echo 0 )"
set_env HTTP_PORT 4000

echo "=== 56: absent or empty HTTP_SERVICE means yes ==="
sed -i '/^HTTP_SERVICE=/d' "$ENV"
run 0 "56: HTTP_SERVICE absent -> installs" setup
check "56: active" "$( wait_active && echo 1 || echo 0 )"
printf 'HTTP_SERVICE=\n' >> "$ENV"
run 0 "56: HTTP_SERVICE empty -> still installed" setup
check "56: active" "$( wait_active && echo 1 || echo 0 )"

echo "=== 53: and no removes it, leaving the data folder alone ==="
set_env HTTP_SERVICE no
run 0 "53: no -> removed" setup
check "53: unit gone" "$( [ ! -e "$UNIT_PATH" ] && echo 1 || echo 0 )"
check "53: data folder intact" "$( [ -f "$ENV" ] && [ -f "$CERT" ] && [ -f "$KEY" ] && echo 1 || echo 0 )"

gu_total
