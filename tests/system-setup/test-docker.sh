#!/usr/bin/env bash
# Host tests for `system-setup docker` (plan phase 7, test cases 31-42).
# INSTALLS AND REMOVES DOCKER - run on the disposable test VM only.
#
#   bash tests/test-docker.sh

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${SCRIPT:-$REPO/system-setup}"
BASHRC="$HOME/.bashrc"
# Where DOCKER_HOME lives since git-utils fix 50-06; it was a ~/.bashrc block.
DHFILE=/etc/profile.d/docker-home.sh
WS="$HOME/docker"
DAEMON=/etc/docker/daemon.json
PASS=0; FAIL=0
declare -a FAILURES=()

ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); FAILURES+=("$1"); }

run() {
    local id="$1" want="$2" pat="$3"; shift 3
    local out rc
    out="$(bash "$SCRIPT" "$@" 2>&1)"; rc=$?
    if [ "$rc" != "$want" ]; then bad "$id: [$*] rc=$rc want=$want :: $(tail -3 <<< "$out")"; return; fi
    if [ -n "$pat" ] && ! grep -qE -- "$pat" <<< "$out"; then bad "$id: [$*] missing /$pat/ :: $(tail -3 <<< "$out")"; return; fi
    ok
}

# run_alt <script> <id> <want_rc> <pattern> -- args...
run_alt() {
    local alt="$1" id="$2" want="$3" pat="$4"; shift 4
    local out rc
    out="$(bash "$alt" "$@" 2>&1)"; rc=$?
    if [ "$rc" != "$want" ]; then bad "$id: [$alt $*] rc=$rc want=$want :: $(tail -3 <<< "$out")"; return; fi
    if [ -n "$pat" ] && ! grep -qE -- "$pat" <<< "$out"; then bad "$id: [$alt $*] missing /$pat/"; return; fi
    ok
}

assert()     { if eval "$2"; then ok; else bad "$1: assertion failed: $2"; fi; }
block_count(){ grep -cF "$1" "$BASHRC" 2>/dev/null || true; }
home_line()  { grep -c "^export DOCKER_HOME='$1'\$" "$DHFILE" 2>/dev/null || true; }
# A NEW login shell, whatever this process inherited: /etc/profile.d is read
# by login shells only, and an exported variable would otherwise leak in.
login_i()    { env -u DOCKER_HOME bash -lic "$1" 2>/dev/null; }

echo "### reset to a known state (this suite must be re-runnable)"
# Test 31 appends an id-less block unconditionally, so a second run would
# otherwise start with two of them and fail its own count assertion.
sed -i '/# >>> system-setup/,/# <<< system-setup/d' "$BASHRC"
# And nothing configured, so the bare run below means the default: a bare run
# KEEPS a configured home, wherever an earlier suite left it.
sudo rm -f "$DHFILE"
echo "installing/converging docker..."
bash "$SCRIPT" docker >/dev/null 2>&1 || { echo "FATAL: install failed"; exit 1; }

echo
echo "=== 32: second run is idempotent ==="
run 32 0 "already configured" docker
if [ "$(block_count '>>> system-setup docker >>>')" = 0 ]; then ok; else bad "C1: a DOCKER_HOME block is back in .bashrc"; fi
if [ "$(home_line "$WS")" = 1 ]; then ok; else bad "C1b: DOCKER_HOME not exported as $WS in $DHFILE"; fi

echo
echo "=== 33: a writable pre-existing workspace keeps its ownership and mode ==="
# The 2026-08-30 fix NARROWED this rule. It used to be "an existing workspace is
# left entirely alone", which meant a workspace the user could not write stayed
# unusable. Now: writable -> touch nothing; not writable -> repair the
# DIRECTORY only. test-docker-workspace.sh covers the repair side and the
# non-recursive guarantee; this case covers the leave-alone side.
sudo chmod 751 "$WS"; sudo chown "${SUDO_USER:-$USER}": "$WS"
sudo touch "$WS/foreign"; sudo chown nobody: "$WS/foreign"
BEFORE="$(stat -c '%U:%G %a' "$WS")"
run 33 0 "" docker
AFTER="$(stat -c '%U:%G %a' "$WS")"
if [ "$BEFORE" = "$AFTER" ]; then ok; else bad "33: a writable workspace changed $BEFORE -> $AFTER"; fi
# and nothing inside it was touched either
if [ "$(stat -c '%U' "$WS/foreign")" = nobody ]; then ok; else bad "33b: a file inside the workspace was chowned"; fi
sudo rm -f "$WS/foreign"
sudo chown "$USER:" "$WS"; sudo chmod 755 "$WS"

echo
echo "=== 34: workspace belongs to the invoking user, not root ==="
assert 34 "[ \"\$(stat -c '%U' '$WS')\" = \"$USER\" ]"
assert 34b "[ \"\$(dirname '$WS')\" = \"\$HOME\" ]"
assert 34c "id -nG $USER | grep -qw docker"

echo
echo "=== 31: the setup-owned .bashrc block survives a docker run ==="
# cmd_setup is phase 12; simulate its id-less block to prove block isolation.
# shellcheck disable=SC2016  # the literal $PATH is the point: this mimics what cmd_setup writes
printf '%s\n%s\n%s\n' '# >>> system-setup >>>' 'export PATH="$PATH:/usr/local/sbin"' '# <<< system-setup <<<' >> "$BASHRC"
run 31 0 "" docker
assert 31b "[ \"\$(block_count '>>> system-setup >>>')\" = 1 ]"
assert 31d "grep -q 'export PATH=' '$BASHRC'"

echo
echo "=== 37: daemon.json merge preserves unrelated keys ==="
sudo rm -f "$DAEMON" "$DAEMON.bak"
sudo mkdir -p /etc/docker
printf '%s\n' '{"log-driver":"json-file","log-opts":{"max-size":"10m"}}' | sudo tee "$DAEMON" >/dev/null
run 37 0 "address pool set to 10.100.0.0/16" docker --network 10.100.0.0/16 --size 24
assert 37b "[ \"\$(sudo jq -r '.[\"log-driver\"]' $DAEMON)\" = 'json-file' ]"
assert 37c "[ \"\$(sudo jq -r '.[\"log-opts\"][\"max-size\"]' $DAEMON)\" = '10m' ]"
assert 37d "[ \"\$(sudo jq -c '.[\"default-address-pools\"]' $DAEMON)\" = '[{\"base\":\"10.100.0.0/16\",\"size\":24}]' ]"
assert 37e "sudo test -f $DAEMON.bak"
echo "--- pool idempotency ---"
run 37f 0 "already configured" docker --network 10.100.0.0/16 --size 24
echo "--- a different pool reconfigures ---"
run 37g 0 "address pool set to 10.200.0.0/16" docker --network 10.200.0.0/16
assert 37h "[ \"\$(sudo jq -c '.[\"default-address-pools\"]' $DAEMON)\" = '[{\"base\":\"10.200.0.0/16\",\"size\":24}]' ]"

echo
echo "=== 38: malformed daemon.json is refused, file untouched ==="
printf '%s' '{ not json' | sudo tee "$DAEMON" >/dev/null
SUM_BEFORE="$(sudo md5sum "$DAEMON" | cut -d' ' -f1)"
run 38 3 "not valid JSON" docker --network 10.111.0.0/16
SUM_AFTER="$(sudo md5sum "$DAEMON" | cut -d' ' -f1)"
if [ "$SUM_BEFORE" = "$SUM_AFTER" ]; then ok; else bad "38b: $DAEMON was modified"; fi
sudo rm -f "$DAEMON"; sudo cp "$DAEMON.bak" "$DAEMON" 2>/dev/null || true

echo
echo "=== --purge no longer exists ==="
run p1 2 "unknown flag" docker -u --purge

echo
echo "=== 40: uninstall keeps /var/lib/docker and the workspace ==="
run 40 0 "Docker removed" docker -u
assert 40b "! dpkg-query -W -f='\${Status}' docker-ce 2>/dev/null | grep -q '^install ok installed$'"
assert 40c "test -d /var/lib/docker"
assert 40d "test -d '$WS'"
assert 40f "[ \"\$(block_count '>>> system-setup >>>')\" = 1 ]"
assert 40h "! test -f /etc/apt/sources.list.d/docker.list"

echo
echo "=== uninstall is non-destructive and says so ==="
run r1 0 "Docker installed" docker
touch "$WS/keep-me.txt"
run u1 0 "NOT removed and are left for you to handle" docker -u
assert u2 "test -d /var/lib/docker"
assert u3 "test -d '$WS'"
assert u4 "test -f '$WS/keep-me.txt'"
assert u5 "! command -v docker >/dev/null"
rm -f "$WS/keep-me.txt"


echo
echo "=== C2-C6: DOCKER_HOME and the guarded shortcuts ==="
# The preceding section leaves docker UNINSTALLED, so converge first;
# C2 is about the SECOND run being idempotent, not the first.
run C2pre 0 "Docker installed" docker
run C2 0 "already configured" docker
assert C2b "[ \"$(home_line "$WS")\" = 1 ]"

echo "--- C6: command-shortcuts must NOT set DOCKER_HOME itself ---"
if grep -qE '^[[:space:]]*(export[[:space:]]+)?DOCKER_HOME=' "$REPO/command-shortcuts"; then
    bad "C6: command-shortcuts still assigns DOCKER_HOME"
else
    ok
fi
if grep -q 'DOCKER_HOME:-' "$REPO/command-shortcuts"; then ok; else bad "C6b: docker shortcuts are not guarded on DOCKER_HOME"; fi

echo "--- C4: with DOCKER_HOME set, the shortcuts activate ---"
bash "$SCRIPT" setup >/dev/null 2>&1
# shellcheck disable=SC2016  # expanded by the login shell, not here
C4OUT="$(login_i 'echo "DH=$DOCKER_HOME"; type dcu 2>/dev/null | head -1')"
if grep -q "DH=$WS" <<< "$C4OUT"; then ok; else bad "C4: DOCKER_HOME not exported :: $C4OUT"; fi
if grep -q 'dcu is aliased' <<< "$C4OUT"; then ok; else bad "C4b: dcu alias missing :: $C4OUT"; fi

echo "--- C5: WITHOUT DOCKER_HOME, shortcuts load but docker aliases stay absent ---"
# This is the state after `setup` but before `docker` has ever run. The
# shortcuts file is sourced; its docker section must simply not activate.
sudo rm -f "$DHFILE"
# shellcheck disable=SC2016  # expanded by the login shell, not here
C5OUT="$(login_i 'echo "DH=[$DOCKER_HOME]"; type dcu 2>/dev/null | head -1')"
if grep -q 'DH=\[\]' <<< "$C5OUT"; then ok; else bad "C5: DOCKER_HOME unexpectedly set :: $C5OUT"; fi
if grep -q 'dcu is aliased' <<< "$C5OUT"; then bad "C5b: docker aliases active without DOCKER_HOME"; else ok; fi
C5ERR="$(env -u DOCKER_HOME bash -lic true 2>&1 | grep -vE '^$|cannot set terminal process group|no job control in this shell')"
if [ -z "$C5ERR" ]; then ok; else bad "C5c: shell errors without DOCKER_HOME :: $C5ERR"; fi
# put it back
run C5d 0 "" docker

echo "--- C3: uninstall removes DOCKER_HOME but keeps the shortcuts ---"
run C3 0 "DOCKER_HOME removed" docker -u
assert C3b "[ ! -e '$DHFILE' ]"
assert C3b2 "[ \"$(block_count '>>> system-setup docker >>>')\" = 0 ]"
assert C3c "[ \"$(block_count '>>> system-setup shortcuts >>>')\" = 1 ]"
assert C3d "test -d '$WS'"
C3OUT="$(login_i 'type dcu 2>/dev/null | head -1')"
if grep -q 'dcu is aliased' <<< "$C3OUT"; then bad "C3e: docker aliases survived uninstall"; else ok; fi
run C3f 0 "Docker installed" docker


echo
echo "=== C7: convergence requires EVERY docker package, not just docker-ce ==="
# A host installed before a package joined DOCKER_PKGS - docker-buildx-plugin,
# say - has docker-ce and not the plugin. Checking only docker-ce reports
# "already configured" and the missing package is never installed.
if grep -q 'docker-buildx-plugin' "$SCRIPT"; then ok; else bad "C7: docker-buildx-plugin is not in the package list"; fi
MISSING="$(bash -c "source '$SCRIPT'; docker_missing_pkgs" 2>/dev/null)"
if [ -z "$MISSING" ]; then ok; else bad "C7b: packages missing on this host: $MISSING"; fi
if bash -c "source '$SCRIPT'; docker_installed" 2>/dev/null; then ok; else bad "C7c: docker_installed is false on a converged host"; fi
# and the predicate really does look past docker-ce
if bash -c "source '$SCRIPT'; pkg_installed() { [ \"\$1\" = docker-ce ]; }; docker_installed" 2>/dev/null; then
    bad "C7d: docker_installed returned true with only docker-ce present"
else ok; fi
# buildx is actually usable, not merely installed
if docker buildx version >/dev/null 2>&1; then ok; else bad "C7e: 'docker buildx version' failed"; fi

echo
echo "passed: $PASS   failed: $FAIL"
if [ "$FAIL" -ne 0 ]; then
    printf '\n'
    for f in "${FAILURES[@]}"; do printf '  FAIL %s\n' "$f"; done
    exit 1
fi
