#!/usr/bin/env bash
# Fix 50-06 Phase 4: `folder move` when the folder is the scripts checkout --
# the one git-utils and system-setup are installed from. Spec cases 43-52.
#
# Three things on a host name that folder: the sbin symlinks, the shortcut
# lines in ~/.bashrc and the service unit. The command rewrites none of them
# itself; it stops the unit, moves, and re-runs the two setups from the new
# place. So what is asserted is the ORDER and the RESULT:
#
#   * the unit is stopped before the folder moves and restarted after --
#     read from a log of every sudo, mv and systemctl call, because
#     `is-active` afterwards would pass even if the stop never happened;
#   * nothing on the host still names the old folder;
#   * a tool that was not installed from the folder is not set up by moving
#     it, and an ordinary checkout touches none of this.
#
# Like suite 35 this installs a real systemd unit and real sbin symlinks, so
# it needs systemd and passwordless sudo and runs on the lab VM. It removes
# the unit, and the harness guard puts the host's own symlinks back.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-fmove-self
git_global_setup

UNIT=git-utils-http
UNIT_PATH="/etc/systemd/system/$UNIT.service"
ENV="$HOME/.config/git-utils/service/.env"
URL="https://127.0.0.1:4000"
SBIN=/usr/local/sbin
SHM="/dev/shm/gu-fmove-self.$$"

if ! command -v systemctl >/dev/null 2>&1 || ! sudo -n true 2>/dev/null || [ "$(id -u)" -eq 0 ]; then
    skip "the whole suite" "needs systemd, passwordless sudo and an ordinary user -- run it on the lab VM"
    gu_total; exit 0
fi

cleanup() {
    sudo systemctl disable --now "$UNIT" >/dev/null 2>&1 || true
    sudo rm -f "$UNIT_PATH"; sudo systemctl daemon-reload
    rm -rf "$SHM"
    # this trap replaces the harness's own, so the sbin guard is called here
    sbin_restore
}
trap cleanup EXIT
cleanup                                        # a leftover from an earlier failed run

SS_SRC="$(realpath "$HERE/../../system-setup")"
SHORTCUTS_SRC="$(realpath "$HERE/../../command-shortcuts")"

# --- helpers ---------------------------------------------------------------
# runs <script> <code> <description> <args...> -- `run`, for a named script
runs()     { local GU="$1"; shift; run "$@"; }
env_val()  { sed -n "s/^$1=//p" "$ENV" | tail -n1; }
set_env()  { sed -i "s|^$1=.*|$1=$2|" "$ENV"; }
active()   { systemctl is-active --quiet "$UNIT"; }
unit_pid() { systemctl show -p MainPID --value "$UNIT"; }
health()   { curl -sk -m 5 -o /dev/null -w '%{http_code}' "$URL/health"; }
wait_active() { local i; for i in $(seq 1 50); do active && [ "$(health)" = "200" ] && return 0; sleep 0.2; done; return 1; }
link_of()  { readlink "$SBIN/$1" 2>/dev/null; }
recorded() { jq -e --arg k "$1" --arg p "$2" '.repositories[$k].locations | any(.path == $p)' "$(store)" >/dev/null 2>&1; }
err_has()  { grep -qF -- "$1" <<< "$LAST_ERR" && echo 1 || echo 0; }
jtest()    { printf '%s' "$LAST_OUT" | jq -e "$@" >/dev/null 2>&1 && echo 1 || echo 0; }
# line_of <fixed text> -- the first line of the call log that starts with it
line_of()  { grep -n -F -- "$1" "$WORK/calls.log" | head -n1 | cut -d: -f1; }
before()   { [ -n "$1" ] && [ -n "$2" ] && [ "$1" -lt "$2" ]; }
unit_names() { grep -qF "$1/" "$UNIT_PATH" 2>/dev/null; }

# Every sudo, mv and systemctl the command starts -- and the setups it
# starts in turn, which inherit PATH. sudo resets PATH for what IT runs, so
# a systemctl behind sudo shows up as one "sudo systemctl ..." line.
mkdir -p "$WORK/wrap"
for t in sudo mv systemctl; do
    real="$(command -v "$t")"
    cat > "$WORK/wrap/$t" <<EOF
#!/bin/sh
printf '%s %s\n' "$t" "\$*" >> "$WORK/calls.log"
exec "$real" "\$@"
EOF
    chmod +x "$WORK/wrap/$t"
done
WRAP="$WORK/wrap:$PATH"

echo "=== fixtures: a scripts checkout, with both tools installed from it ==="
A="$WORK/a"; B="$WORK/b"; mkdir -p "$A" "$B"
make_repo 1 sc1 scorg scripts
cp "$GU_SRC" "$WORK/seed1/git-utils"
cp "$SS_SRC" "$WORK/seed1/system-setup"
cp "$SHORTCUTS_SRC" "$WORK/seed1/command-shortcuts"
mkdir -p "$WORK/seed1/git-utils-http"
cp "$HTTP_SRC" "$(dirname "$HTTP_SRC")/$UNIT.service" "$WORK/seed1/git-utils-http/"
chmod +x "$WORK/seed1/git-utils" "$WORK/seed1/system-setup"
push_seed 1
run 0 "add sc1" repo add scorg/scripts/main -n sc1
run 0 "clone it" repo clone sc1 "$A/scripts"
make_repo 2 ord ordorg plain
echo hi > "$WORK/seed2/f"; push_seed 2
run 0 "add an ordinary repo" repo add ordorg/plain/main -n ord
run 0 "clone it" repo clone ord "$A/plain"

S="$A/scripts"
# The host's own symlinks go; the guard armed by gu_init puts them back.
sudo rm -f "$SBIN/git-utils" "$SBIN/system-setup"
rm -f "$ENV"                                   # setup then creates one with HTTP_SERVICE=yes
runs "$S/git-utils" 0 "git-utils setup, from the clone" setup -o keeporg
runs "$S/system-setup" 0 "system-setup setup, from the clone" setup
# systemd gives a User= unit that user's REAL home, and the store under test
# lives in the harness's. The environment file is where a unit's HOME can be
# said, so case 51 can ask the service something that reads the store.
printf 'HOME=%s\n' "$HOME" >> "$ENV"
runs "$S/git-utils" 0 "git-utils setup again, to restart with that HOME" setup
TOKEN="$(env_val HTTP_TOKEN)"
check "fixture: both sbin symlinks point into the clone" \
    "$( [ "$(link_of git-utils)" = "$S/git-utils" ] && [ "$(link_of system-setup)" = "$S/system-setup" ] && echo 1 || echo 0 )"
check "fixture: the unit runs from the clone and answers" "$( unit_names "$S" && wait_active && echo 1 || echo 0 )"
check "fixture: ~/.bashrc sources the clone's shortcuts and holds the default org" \
    "$( grep -qF "$S/command-shortcuts" "$HOME/.bashrc" && grep -qx 'export GH_DEFAULT_ORG="keeporg"' "$HOME/.bashrc" && echo 1 || echo 0 )"

echo "=== 52: an ordinary checkout touches none of this ==="
PID0="$(unit_pid)"; BR0="$(md5sum < "$HOME/.bashrc")"; : > "$WORK/calls.log"
PATH="$WRAP" runs "$SBIN/git-utils" 0 "52: an ordinary checkout moved -> 0" folder move "$A/plain" "$B"
check "52: moved" "$( [ -d "$B/plain/.git" ] && [ ! -e "$A/plain" ] && echo 1 || echo 0 )"
check "52: no sudo and no systemctl was started" "$( grep -qE '^(sudo|systemctl) ' "$WORK/calls.log" && echo 0 || echo 1 )"
check "52: no setup was re-run" "$( [ "$(err_has 'setup')" = "0" ] && [ "$(md5sum < "$HOME/.bashrc")" = "$BR0" ] && echo 1 || echo 0 )"
check "52: the unit is untouched: same main PID, still active" "$( active && [ "$(unit_pid)" = "$PID0" ] && echo 1 || echo 0 )"

echo "=== 49: the service is installed and sudo is not available ==="
# Every command on PATH except sudo, so `command -v sudo` fails for real.
mkdir -p "$WORK/nosudo"
IFS=: read -r -a PATH_DIRS <<< "$PATH"
for ((i = ${#PATH_DIRS[@]} - 1; i >= 0; i--)); do
    for f in "${PATH_DIRS[$i]}"/*; do
        [ -x "$f" ] && [ "$(basename "$f")" != "sudo" ] && ln -sf "$f" "$WORK/nosudo/$(basename "$f")"
    done
done
PID0="$(unit_pid)"; ST0="$(md5sum < "$(store)")"
PATH="$WORK/nosudo" runs "$SBIN/git-utils" 1 "49: sudo unavailable -> 1" folder move "$S" "$B"
check "49: it says what it needs" "$(err_has 'sudo')"
check "49: nothing moved" "$( [ -x "$S/git-utils" ] && [ ! -e "$B/scripts" ] && [ "$(md5sum < "$(store)")" = "$ST0" ] && echo 1 || echo 0 )"
check "49: the unit was never stopped: same main PID, still active" "$( active && [ "$(unit_pid)" = "$PID0" ] && echo 1 || echo 0 )"
check "49: no document" "$( [ -z "$LAST_OUT" ] && echo 1 || echo 0 )"

echo "=== 43-45, 51: both tools installed from it, service on ==="
PID0="$(unit_pid)"; : > "$WORK/calls.log"
N="$B/scripts"
PATH="$WRAP" runs "$SBIN/git-utils" 0 "43: the scripts checkout moved -> 0" folder move "$S" "$B"
check "43: the folder is at the destination, gone from the source" "$( [ -x "$N/git-utils" ] && [ ! -e "$S" ] && echo 1 || echo 0 )"
check "38: stdout is the new path and nothing else -- two setups ran in between" "$( [ "$LAST_OUT" = "$N" ] && echo 1 || echo 0 )"
L_STOP="$(line_of "sudo systemctl stop $UNIT")"
L_MOVE="$(line_of "mv -T -- $S $N")"
L_START="$(line_of "sudo systemctl restart $UNIT")"
check "43: the unit was stopped BEFORE the folder moved" "$( before "$L_STOP" "$L_MOVE" && echo 1 || echo 0 )"
check "43: and restarted AFTER it" "$( before "$L_MOVE" "$L_START" && echo 1 || echo 0 )"
check "43: both setups were re-run, and said so on stderr" \
    "$( [ "$(err_has 'running git-utils setup')" = "1" ] && [ "$(err_has 'running system-setup setup')" = "1" ] && echo 1 || echo 0 )"
check "43: the unit names the new folder in all three places" \
    "$( grep -qx "Environment=GIT_UTILS=$N/git-utils" "$UNIT_PATH" \
        && grep -qx "WorkingDirectory=$N/git-utils-http" "$UNIT_PATH" \
        && grep -qx "ExecStart=/usr/bin/python3 $N/git-utils-http/server.py" "$UNIT_PATH" && echo 1 || echo 0 )"
check "43: and the old folder nowhere" "$( unit_names "$S" && echo 0 || echo 1 )"
check "43: the unit is active and answering" "$( wait_active && echo 1 || echo 0 )"
check "43: with a new main PID" "$( [ "$(unit_pid)" != "$PID0" ] && [ "$(unit_pid)" != "0" ] && echo 1 || echo 0 )"
check "43: systemd-analyze verify is clean on the re-rendered unit" "$( [ -z "$(systemd-analyze verify "$UNIT_PATH" 2>&1)" ] && echo 1 || echo 0 )"
check "44: both sbin symlinks point into the new folder" \
    "$( [ "$(link_of git-utils)" = "$N/git-utils" ] && [ "$(link_of system-setup)" = "$N/system-setup" ] && echo 1 || echo 0 )"
check "45: ~/.bashrc sources the shortcuts from the new folder" "$( grep -qF "$N/command-shortcuts" "$HOME/.bashrc" && echo 1 || echo 0 )"
check "45: and no line names the old one" "$( grep -qF "$S/" "$HOME/.bashrc" && echo 0 || echo 1 )"
check "45: the default org survived the flagless re-run" "$( grep -qx 'export GH_DEFAULT_ORG="keeporg"' "$HOME/.bashrc" && echo 1 || echo 0 )"
check "the record names the new folder" "$( recorded sc1 "$N" && ! recorded sc1 "$S" && echo 1 || echo 0 )"
# 51: an authenticated read goes through the server to git-utils -- by the
# path the unit now gives it -- and back.
BODY="$(curl -sk -m 20 -H "Authorization: Bearer $TOKEN" -w '\n%{http_code}' "$URL/repositories")"
[ "${BODY##*$'\n'}" = "200" ] || printf '       response: %s\n' "$BODY"
check "51: a GET on the service after the move -> 200" "$( [ "${BODY##*$'\n'}" = "200" ] && echo 1 || echo 0 )"
check "51: and it answers from the store" \
    "$( printf '%s' "${BODY%$'\n'*}" | jq -e '.ok == true and (.result | tostring | contains("sc1"))' >/dev/null 2>&1 && echo 1 || echo 0 )"

echo "=== 50: a setup fails after the move ==="
S="$N"; N="$A/scripts"
set_env HTTP_SERVICE maybe
PATH="$WRAP" runs "$SBIN/git-utils" 1 "50: git-utils setup fails at the new place -> its code, 1" \
    folder move "$S" "$A" --output-format json
check "50: the folder did move, and the record with it" "$( [ -x "$N/git-utils" ] && [ ! -e "$S" ] && recorded sc1 "$N" && echo 1 || echo 0 )"
check "50: the message says the move succeeded" "$(err_has "$N was moved and its record updated")"
check "50: and names the command to run" "$(err_has "bash $N/git-utils setup")"
check "50: a document, because the folder moved: the new path, status 1" \
    "$(jtest --arg p "$N" '.path == $p and .status.code == 1 and .status.status == "Failed"')"
check "50: system-setup's setup still ran -- the two are independent" \
    "$( [ "$(link_of system-setup)" = "$N/system-setup" ] && grep -qF "$N/command-shortcuts" "$HOME/.bashrc" && echo 1 || echo 0 )"
check "50: the unit is as the message implies: stopped, still naming the old folder" \
    "$( ! active && unit_names "$S" && echo 1 || echo 0 )"
set_env HTTP_SERVICE yes
runs "$N/git-utils" 0 "50: the named command, once .env is put right" setup
check "50: and the service is back, from the new folder" "$( wait_active && unit_names "$N" && ! unit_names "$S" && echo 1 || echo 0 )"

echo "=== 46: HTTP_SERVICE=no ==="
S="$N"; N="$B/scripts"
set_env HTTP_SERVICE no
runs "$S/git-utils" 0 "setup removes the unit" setup
check "fixture: no unit file" "$( [ ! -e "$UNIT_PATH" ] && echo 1 || echo 0 )"
: > "$WORK/calls.log"
PATH="$WRAP" runs "$SBIN/git-utils" 0 "46: moved with the service off -> 0" folder move "$S" "$B"
check "46: no systemd call at all, directly or through sudo" "$( grep -q 'systemctl' "$WORK/calls.log" && echo 0 || echo 1 )"
check "46: the symlinks still followed the folder" \
    "$( [ "$(link_of git-utils)" = "$N/git-utils" ] && [ "$(link_of system-setup)" = "$N/system-setup" ] && echo 1 || echo 0 )"
check "46: and no unit appeared" "$( [ ! -e "$UNIT_PATH" ] && echo 1 || echo 0 )"

echo "=== 47: only git-utils is installed from it ==="
S="$N"; N="$A/scripts"
sudo rm -f "$SBIN/system-setup"
PATH="$WRAP" runs "$SBIN/git-utils" 0 "47: moved -> 0" folder move "$S" "$A"
check "47: git-utils' symlink followed" "$( [ "$(link_of git-utils)" = "$N/git-utils" ] && echo 1 || echo 0 )"
check "47: git-utils setup ran, system-setup setup did not" \
    "$( [ "$(err_has 'running git-utils setup')" = "1" ] && [ "$(err_has 'running system-setup setup')" = "0" ] && echo 1 || echo 0 )"
check "47: so no system-setup symlink was created" "$( [ ! -e "$SBIN/system-setup" ] && [ ! -L "$SBIN/system-setup" ] && echo 1 || echo 0 )"
check "47: and the shortcut lines were not rewritten -- they still name the old folder" \
    "$( grep -qF "$S/command-shortcuts" "$HOME/.bashrc" && ! grep -qF "$N/command-shortcuts" "$HOME/.bashrc" && echo 1 || echo 0 )"

echo "=== 48: the sbin symlinks belong to another checkout ==="
S="$N"; N="$B/scripts"
# Live symlinks to scripts that exist somewhere else. The command is run
# from INSIDE the folder being moved, and still has nothing to re-install.
sudo ln -sfn "$WORK/git-utils" "$SBIN/git-utils"
sudo ln -sfn "$SS_SRC" "$SBIN/system-setup"
BR0="$(md5sum < "$HOME/.bashrc")"; : > "$WORK/calls.log"
PATH="$WRAP" runs "$S/git-utils" 0 "48: moved by its own script -> 0" folder move "$S" "$B"
check "48: the folder moved" "$( [ -x "$N/git-utils" ] && [ ! -e "$S" ] && echo 1 || echo 0 )"
check "48: both symlinks are left exactly as they were" \
    "$( [ "$(link_of git-utils)" = "$WORK/git-utils" ] && [ "$(link_of system-setup)" = "$SS_SRC" ] && echo 1 || echo 0 )"
check "48: no setup was re-run: nothing on stderr, ~/.bashrc byte-identical, no sudo" \
    "$( [ "$(err_has 'setup')" = "0" ] && [ "$(md5sum < "$HOME/.bashrc")" = "$BR0" ] && ! grep -q '^sudo ' "$WORK/calls.log" && echo 1 || echo 0 )"

echo "=== installed from it, moved by a git-utils that runs from somewhere else ==="
# The description decided this by where the running script is. What matters
# is what is installed: a second checkout moving the installed one must not
# leave the host with a dangling symlink.
S="$N"; N="$A/scripts"
sudo rm -f "$SBIN/git-utils" "$SBIN/system-setup"
runs "$S/git-utils" 0 "git-utils setup, from the folder" setup
runs "$S/system-setup" 0 "system-setup setup, from the folder" setup
run 0 "moved by the harness copy of git-utils -> 0" folder move "$S" "$A"
check "both symlinks followed the folder" \
    "$( [ "$(link_of git-utils)" = "$N/git-utils" ] && [ "$(link_of system-setup)" = "$N/system-setup" ] && echo 1 || echo 0 )"
check "and so did the shortcut lines" \
    "$( grep -qF "$N/command-shortcuts" "$HOME/.bashrc" && ! grep -qF "$S/" "$HOME/.bashrc" && echo 1 || echo 0 )"

echo "=== a script that moves its own folder across filesystems ==="
# The copy is followed by the removal of the very file bash is reading the
# running script from. It has to finish, and finish the setups too.
mkdir -p "$SHM" 2>/dev/null
if [ -d "$SHM" ] && [ "$(stat -c %d "$SHM")" != "$(stat -c %d "$A")" ]; then
    S="$N"; N="$SHM/scripts"
    PATH="$WRAP" runs "$SBIN/git-utils" 0 "moved by its own symlink onto another filesystem -> 0" folder move "$S" "$SHM"
    check "it arrived, and the source is gone" "$( [ -x "$N/git-utils" ] && [ ! -e "$S" ] && echo 1 || echo 0 )"
    check "stdout is still only the new path" "$( [ "$LAST_OUT" = "$N" ] && echo 1 || echo 0 )"
    check "the script went on to re-run both setups after its own file was removed" \
        "$( [ "$(link_of git-utils)" = "$N/git-utils" ] && [ "$(link_of system-setup)" = "$N/system-setup" ] && echo 1 || echo 0 )"
    check "the record names the new folder" "$( recorded sc1 "$N" && echo 1 || echo 0 )"
    runs "$SBIN/git-utils" 0 "and the installed command works from there" folder repo "$N"
    check "it names the key" "$( [ "$LAST_OUT" = "sc1" ] && echo 1 || echo 0 )"
else
    skip "a self-move across filesystems" "/dev/shm is absent or on the same device"
fi

gu_total
