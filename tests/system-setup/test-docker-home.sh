#!/usr/bin/env bash
# Host tests for `system-setup docker --home` and where DOCKER_HOME lives
# (git-utils fix 50-06, phase 7; spec cases 122-133).
#
# Assumes Docker is already installed and converged on this host, like
# test-docker-workspace.sh. Only case 132 removes it, last, and puts it back.
#
# WRITES THE REAL /etc/profile.d/docker-home.sh AND THE REAL ~/.bashrc - there
# is no other place a login shell reads them from. Both are saved first and
# put back on exit, as found.
#
# Four things here could look right and be wrong:
#
#   * "Bare re-run keeps the home" must hold on BOTH paths through the
#     command: the "already configured" shortcut, and a run that has
#     something else to converge.
#   * The quoting is tested by a real login shell, not by reading the file:
#     a path holding $(...) is written, logged in with, and the file it
#     would have created must not exist.
#   * A file that is not ours stops the command BEFORE anything is changed -
#     including before --uninstall removes Docker.
#   * The old ~/.bashrc block goes in the same run: ~/.bashrc is read after
#     /etc/profile.d, so a block left behind would win.
#
#   bash tests/test-docker-home.sh

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${SCRIPT:-$REPO/system-setup}"

USER_NAME="${SUDO_USER:-$USER}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
DEFAULT_WS="$USER_HOME/docker"
DHFILE=/etc/profile.d/docker-home.sh
BASHRC="$USER_HOME/.bashrc"
BASHRC_SAVE=/tmp/ss-dh-bashrc.save
DH_SAVE=/tmp/ss-dh-file.save
SCRATCH=/tmp/ss-dh-scratch
WS=/srv/dh1
WS2=/srv/dh2
FIRST=/srv/dh-first
# Everything a double-quoted export would have expanded or tripped over.
# No slash in the payloads: the marker then lands in the shell's own cwd.
# shellcheck disable=SC2016  # the literal $( ) and backticks are the point
EVIL='/srv/dh$(touch ss-dh-pwned)`touch ss-dh-pwned2`"q\z'
# The two payloads alone, for the control: a string bash can still parse
# between double quotes.
# shellcheck disable=SC2016
PAYLOAD='/srv/dh$(touch ss-dh-pwned)`touch ss-dh-pwned2`'
PASS=0; FAIL=0
declare -a FAILURES=()

ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); FAILURES+=("$1"); }

# run <id> <want_rc> <pattern> -- args...   (sets OUT)
run() {
    local id="$1" want="$2" pat="$3"; shift 3
    local rc
    OUT="$(bash "$SCRIPT" "$@" 2>&1)"; rc=$?
    if [ "$rc" != "$want" ]; then bad "$id: [$*] rc=$rc want=$want :: $(tail -3 <<< "$OUT")"; return; fi
    if [ -n "$pat" ] && ! grep -qE -- "$pat" <<< "$OUT"; then bad "$id: [$*] missing /$pat/ :: $(tail -3 <<< "$OUT")"; return; fi
    ok
}
# is <id> <actual> <expected>
is() { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', want '$3'"; fi; }
chk() { if [ "$2" = "1" ]; then ok; else bad "$1"; fi; }

owner()    { stat -c '%U' "$1" 2>/dev/null; }
dh_value() { sed -n "s/^export DOCKER_HOME='\(.*\)'\$/\1/p" "$DHFILE" 2>/dev/null; }
dh_sum()   { if [ -e "$DHFILE" ] || [ -L "$DHFILE" ]; then sudo cat "$DHFILE" 2>/dev/null | md5sum | cut -d' ' -f1; else echo absent; fi; }
dh_put()   { printf '%s' "$1" | sudo tee "$DHFILE" >/dev/null; sudo chown root:root "$DHFILE"; sudo chmod 644 "$DHFILE"; }
block_n()  { grep -cF "$1" "$BASHRC" 2>/dev/null || true; }
has_old()  { grep -q '^export DOCKER_HOME=' "$BASHRC" && echo 1 || echo 0; }
# What a NEW login shell has, whatever this process inherited.
# shellcheck disable=SC2016  # expanded by the login shell, not here
login_dh() { ( cd "$SCRATCH" && env -u DOCKER_HOME bash -lc 'printf %s "$DOCKER_HOME"' 2>/dev/null ); }
drop_old() { sed -i '/^# >>> system-setup docker >>>$/,/^# <<< system-setup docker <<<$/d' "$BASHRC"; }
fresh()    { sudo rm -rf "$DHFILE"; drop_old; }
old_block() {
    drop_old
    printf '%s\n' '# >>> system-setup docker >>>' "export DOCKER_HOME=\"$1\"" '# <<< system-setup docker <<<' >> "$BASHRC"
}

cleanup_all() {
    sudo rm -rf "$WS" "$WS2" "$FIRST" "$EVIL" "/srv/it's" /srv/dh-nl /root/ss-dh-pwned /root/ss-dh-pwned2 "$SCRATCH"
    # What case 127 would leave behind if the old block's value were ever
    # taken as text again: the workspace it names, created literally.
    # shellcheck disable=SC2016  # literal names, not expansions
    sudo rm -rf '/srv/$USER' '/srv/`id -un`' '/srv/a\b' '/srv/a"b'
    sudo rm -rf "$DHFILE"
    if [ -f "$DH_SAVE" ]; then sudo install -m 0644 -o root -g root "$DH_SAVE" "$DHFILE"; rm -f "$DH_SAVE"; fi
    if [ -f "$BASHRC_SAVE" ]; then cp "$BASHRC_SAVE" "$BASHRC"; rm -f "$BASHRC_SAVE"; fi
    rm -f /tmp/ss-dh.json /tmp/ss-dh-ref
}
trap cleanup_all EXIT

echo "### preparing"
if ! command -v docker >/dev/null 2>&1; then
    echo "FATAL: docker is not installed; run test-docker.sh first"; exit 1
fi
cp "$BASHRC" "$BASHRC_SAVE"
rm -f "$DH_SAVE"
if [ -f "$DHFILE" ] && [ ! -L "$DHFILE" ]; then cat "$DHFILE" > "$DH_SAVE"; fi
sudo mkdir -p /srv
sudo rm -rf "$WS" "$WS2" "$FIRST" "$EVIL" /root/ss-dh-pwned /root/ss-dh-pwned2 "$SCRATCH"
mkdir -p "$SCRATCH"
# the shortcuts block, so that case 125 has a `d` to look for
bash "$SCRIPT" setup >/dev/null 2>&1
echo "  user=$USER_NAME  default=$DEFAULT_WS  file=$DHFILE"

echo
echo "=== arguments ==="
SUM0="$(dh_sum)"
run a1 2 "--home requires a value" docker --home
run a2 2 "invalid --home: 'srv/dh' \(must be an absolute path\)" docker --home srv/dh
run a3 2 "refusing to use / as the workspace" docker --home /
run a4 2 "cannot be combined with --home" docker --uninstall --home "$WS"
run a5 2 "cannot be combined with --workspace" docker --uninstall -w "$WS"
run a6 0 "--home <path>" docker -h
chk a6b "$(grep -q '/etc/profile.d/docker-home.sh' <<< "$OUT" && echo 1 || echo 0)"
is a7 "$(dh_sum)" "$SUM0"

echo
echo "=== 128: a host with nothing configured gets the default ==="
fresh
run 128 0 "exported in $DHFILE" docker
is 128b "$(dh_value)" "$DEFAULT_WS"
chk 128c "$([ -d "$DEFAULT_WS" ] && echo 1 || echo 0)"
chk 128d "$(grep -q 'log in again' <<< "$OUT" && grep -qF ". $DHFILE" <<< "$OUT" && echo 1 || echo 0)"

echo
echo "=== 122: --home creates the folder and writes the file ==="
run 122 0 "created workspace folder $WS" docker --home "$WS"
chk 122b "$([ -d "$WS" ] && echo 1 || echo 0)"
is 122c "$(owner "$WS")" "$USER_NAME"
is 122d "$(stat -c '%a' "$WS")" 755
is 122e "$(dh_value)" "$WS"
cp "$DHFILE" /tmp/ss-dh-ref
echo "--- and --workspace, -w and the = forms do exactly the same ---"
for form in "--workspace $WS" "-w $WS" "--home=$WS" "--workspace=$WS"; do
    fresh; sudo rm -rf "$WS"
    # shellcheck disable=SC2086  # two words on purpose for the separate-value forms
    run "122 [$form]" 0 "created workspace folder $WS" docker $form
    chk "122 [$form]: the same file, byte for byte" "$(cmp -s "$DHFILE" /tmp/ss-dh-ref && echo 1 || echo 0)"
done

echo
echo "=== 123: the file ==="
is 123a "$(grep -vc '^#' "$DHFILE")" 1
is 123b "$(grep -v '^#' "$DHFILE")" "export DOCKER_HOME='$WS'"
is 123c "$(stat -c '%U:%G %a' "$DHFILE")" "root:root 644"
chk 123d "$(bash -n "$DHFILE" 2>/dev/null && echo 1 || echo 0)"
# nothing but the file itself: no temp file a login could source or trip on
is 123e "$(find /etc/profile.d -maxdepth 1 -name 'docker-home*' | wc -l)" 1
is 123f "$(has_old)" 0

echo
echo "=== 125: a new login shell ==="
is 125a "$(login_dh)" "$WS"
D_TYPE="$(env -u DOCKER_HOME bash -lic 'type d 2>/dev/null | head -1' 2>/dev/null)"
chk "125b: the d shortcut is defined :: $D_TYPE" "$(grep -q 'd is a function' <<< "$D_TYPE" && echo 1 || echo 0)"
# every account, not only the one that ran the command
is 125c "$(sudo -i printenv DOCKER_HOME 2>/dev/null)" "$WS"

echo
echo "=== 126: a bare re-run keeps the configured home ==="
run 126 0 "already configured" docker
is 126b "$(dh_value)" "$WS"
echo "--- and on the OTHER path, where there is something to converge ---"
sudo chmod 600 "$DHFILE"
run 126c 0 "exported in $DHFILE" docker
chk 126d "$(grep -q 'already configured' <<< "$OUT" && echo 0 || echo 1)"
is 126e "$(dh_value)" "$WS"
is 126f "$(stat -c '%U:%G %a' "$DHFILE")" "root:root 644"
sudo chown "$USER_NAME:" "$DHFILE"
run 126g 0 "exported in $DHFILE" docker
is 126h "$(stat -c '%U:%G %a' "$DHFILE")" "root:root 644"
is 126i "$(dh_value)" "$WS"
echo "--- comments and blank lines are still our file ---"
dh_put "# a note somebody added

export DOCKER_HOME='$WS'
"
run 126j 0 "already configured" docker
is 126k "$(login_dh)" "$WS"

echo
echo "=== 124: an old ~/.bashrc block is removed in the same run ==="
old_block "$WS"
PATH_BLOCKS="$(block_n '# >>> system-setup >>>')"; SC_BLOCKS="$(block_n '# >>> system-setup shortcuts >>>')"
MODE0="$(stat -c '%a' "$BASHRC")"
# the block says the same path the file does - and still it is not "configured"
run 124 0 "removed the old DOCKER_HOME block from $BASHRC" docker
chk 124b "$(grep -q 'already configured' <<< "$OUT" && echo 0 || echo 1)"
is 124c "$(has_old)" 0
is 124d "$(block_n '# >>> system-setup docker >>>')" 0
is 124e "$(owner "$BASHRC")" "$USER_NAME"
is 124f "$(stat -c '%a' "$BASHRC")" "$MODE0"
is 124g "$(block_n '# >>> system-setup >>>')" "$PATH_BLOCKS"
is 124h "$(block_n '# >>> system-setup shortcuts >>>')" "$SC_BLOCKS"
echo "--- with --home: the stale block must not win at the next login ---"
old_block "$WS"
run 124i 0 "removed the old DOCKER_HOME block" docker --home "$WS2"
is 124j "$(has_old)" 0
is 124k "$(login_dh)" "$WS2"
echo "--- file and block disagreeing: the file is what is configured ---"
old_block "$WS"
run 124l 0 "removed the old DOCKER_HOME block" docker
is 124m "$(dh_value)" "$WS2"
is 124n "$(has_old)" 0

echo
echo "=== 127: a host with only the old block ==="
fresh; old_block "$WS"
run 127 0 "exported in $DHFILE" docker
is 127b "$(dh_value)" "$WS"
is 127c "$(has_old)" 0
is 127d "$(login_dh)" "$WS"
echo "--- an old block whose value the shell would have expanded is not guessed at ---"
fresh
# Each begins with / on purpose (all but the last): a value refused only for
# being relative would say nothing about the characters in it.
# shellcheck disable=SC2016  # the literal $ and backticks are the point
for v in '/srv/$USER/dh' '/srv/`id -un`/dh' '/srv/a\b' '/srv/a"b' '$HOME/docker'; do
    old_block "$v"
    B_SUM="$(md5sum < "$BASHRC")"
    run "127e [$v]" 1 "re-run with --home" docker
    chk "127f [$v]: names the file it could not read a path from" "$(grep -qF "$BASHRC" <<< "$OUT" && echo 1 || echo 0)"
    chk "127g [$v]: nothing was written" "$([ ! -e "$DHFILE" ] && echo 1 || echo 0)"
    is "127h [$v]" "$(md5sum < "$BASHRC")" "$B_SUM"
done
run 127i 0 "removed the old DOCKER_HOME block" docker --home "$WS"
is 127j "$(dh_value)" "$WS"
is 127k "$(has_old)" 0
echo "--- a legacy docker-id block that only SOURCES a file is setup's, not ours ---"
drop_old
printf '%s\n' '# >>> system-setup docker >>>' '[ -f "/nonexistent/x" ] && . "/nonexistent/x"' '# <<< system-setup docker <<<' >> "$BASHRC"
sudo chmod 600 "$DHFILE"                       # so the run converges rather than short-circuits
run 127l 0 "exported in $DHFILE" docker
is 127m "$(block_n '# >>> system-setup docker >>>')" 1
drop_old

echo
echo "=== 129: given twice, the last wins ==="
run 129 0 "created workspace folder $WS2|workspace folder already present: $WS2" docker --home "$FIRST" --home "$WS2"
is 129b "$(dh_value)" "$WS2"
chk 129c "$([ ! -e "$FIRST" ] && echo 1 || echo 0)"
run 129d 0 "" docker --home "$WS2" --workspace "$WS"
is 129e "$(dh_value)" "$WS"
run 129f 0 "" docker -w "$WS" --home="$WS2"
is 129g "$(dh_value)" "$WS2"
chk 129h "$([ ! -e "$FIRST" ] && echo 1 || echo 0)"

echo
echo "=== 130: a path that cannot be single-quoted is refused ==="
SUM0="$(dh_sum)"
run 130 2 "invalid --home: the path must not contain a single quote or a newline" docker --home "/srv/it's"
run 130b 2 "invalid --workspace: the path must not contain" docker --workspace "/srv/it's"
run 130c 2 "invalid --home: the path must not contain" docker --home "/srv/dh-nl
x"
printf '%s\n' "{\"docker\":{\"workspace\":\"/srv/it's\"}}" > /tmp/ss-dh.json
run 130d 2 "docker.workspace: the path must not contain a single quote" file /tmp/ss-dh.json
printf '%s\n' '{"docker":{"workspace":"/srv/dh-nl\nx"}}' > /tmp/ss-dh.json
run 130e 2 "docker.workspace: the path must not contain" file /tmp/ss-dh.json
is 130f "$(dh_sum)" "$SUM0"
chk 130g "$([ ! -e "/srv/it's" ] && [ ! -e /srv/dh-nl ] && echo 1 || echo 0)"

echo
echo "=== 131: \$( ) in the path is text ==="
# control: the same text between DOUBLE quotes - what the old block wrote - runs
( cd "$SCRATCH" && bash -c "export X=\"$PAYLOAD\"" ) 2>/dev/null
chk "131 control: double-quoted, the payload runs" "$([ -e "$SCRATCH/ss-dh-pwned" ] && [ -e "$SCRATCH/ss-dh-pwned2" ] && echo 1 || echo 0)"
rm -f "$SCRATCH/ss-dh-pwned" "$SCRATCH/ss-dh-pwned2"
run 131 0 "exported in $DHFILE" docker --home "$EVIL"
is 131b "$(dh_value)" "$EVIL"
chk 131c "$([ -d "$EVIL" ] && echo 1 || echo 0)"
# real login shells: this account's, an interactive one, and root's
is 131d "$(login_dh)" "$EVIL"
( cd "$SCRATCH" && env -u DOCKER_HOME bash -lic true ) >/dev/null 2>&1
sudo -i true >/dev/null 2>&1
chk "131e: nothing was executed by this account's login" "$([ ! -e "$SCRATCH/ss-dh-pwned" ] && [ ! -e "$SCRATCH/ss-dh-pwned2" ] && [ ! -e "$USER_HOME/ss-dh-pwned" ] && echo 1 || echo 0)"
chk "131f: nor by root's" "$(sudo test ! -e /root/ss-dh-pwned && sudo test ! -e /root/ss-dh-pwned2 && echo 1 || echo 0)"
# and it reads back as itself: the re-run recognises its own file
run 131g 0 "already configured" docker
is 131h "$(dh_value)" "$EVIL"
run 131i 0 "" docker --home "$WS"

echo
echo "=== 133: a file that is not ours stops the command, untouched ==="
sudo rm -rf "$WS2"
not_ours() {
    local id="$1" s
    s="$(dh_sum)"
    run "133 [$id] bare" 1 "$DHFILE is not in the form this command writes" docker
    run "133 [$id] --home" 1 "$DHFILE is not in the form this command writes" docker --home "$WS2"
    is "133 [$id] untouched" "$(dh_sum)" "$s"
}
dh_put "export DOCKER_HOME=\"$WS\"
";                                                not_ours "double quotes"
dh_put "export DOCKER_HOME=$WS
";                                                not_ours "no quotes"
dh_put "export DOCKER_HOME='$WS'
export OTHER=1
";                                                not_ours "a second statement"
dh_put "export DOCKER_HOME='$WS'; touch /tmp/x
";                                                not_ours "a command after it"
dh_put "export DOCKER_HOME='$WS'
export DOCKER_HOME='$WS2'
";                                                not_ours "two exports"
dh_put "DOCKER_HOME='$WS'
";                                                not_ours "not exported"
dh_put "";                                        not_ours "empty"
dh_put "# only a comment
";                                                not_ours "comment only"
dh_put "export DOCKER_HOME='$WS'"$'\r\n';         not_ours "CRLF"
dh_put "export DOCKER_HOME='srv/dh1'
";                                                not_ours "a relative path"
dh_put "export DOCKER_HOME='/'
";                                                not_ours "the root"
dh_put "export DOCKER_HOME='$WS/'
";                                                not_ours "not normalised"
sudo rm -f "$DHFILE"; sudo ln -s /tmp/ss-dh-ref "$DHFILE"
not_ours "a symlink, even to a good file"
chk "133: the symlink is still a symlink" "$([ -L "$DHFILE" ] && echo 1 || echo 0)"
sudo rm -f "$DHFILE"; sudo mkdir "$DHFILE"
not_ours "a directory"
sudo rmdir "$DHFILE"
chk "133: none of those runs created the folder it was asked for" "$([ ! -e "$WS2" ] && echo 1 || echo 0)"
echo "--- and --uninstall stops too, BEFORE it removes Docker ---"
dh_put "export DOCKER_HOME=\"$WS\"
"
S133="$(dh_sum)"
run 133u 1 "$DHFILE is not in the form this command writes" docker --uninstall
is 133v "$(dh_sum)" "$S133"
chk "133w: docker is still installed" "$(dpkg-query -W -f='${Status}' docker-ce 2>/dev/null | grep -q '^install ok installed$' && echo 1 || echo 0)"
echo "--- without a trailing newline it is still one export line, and ours ---"
dh_put "export DOCKER_HOME='$WS'"
run 133x 0 "already configured" docker

echo
echo "=== 132: --uninstall removes the file, and the old block if there is one ==="
old_block "$WS"
SC_BLOCKS="$(block_n '# >>> system-setup shortcuts >>>')"
run 132 0 "DOCKER_HOME removed from $DHFILE" docker --uninstall
chk 132b "$([ ! -e "$DHFILE" ] && echo 1 || echo 0)"
is 132c "$(has_old)" 0
chk 132d "$(grep -q 'removed the old DOCKER_HOME block' <<< "$OUT" && echo 1 || echo 0)"
is 132e "$(block_n '# >>> system-setup shortcuts >>>')" "$SC_BLOCKS"
is 132f "$(owner "$BASHRC")" "$USER_NAME"
chk 132g "$([ -d "$WS" ] && echo 1 || echo 0)"
is 132h "$(login_dh)" ""
D_TYPE="$(env -u DOCKER_HOME bash -lic 'type d 2>/dev/null | head -1' 2>/dev/null)"
chk "132i: the shortcuts are gone with it" "$(grep -q 'd is a function' <<< "$D_TYPE" && echo 0 || echo 1)"
echo "--- and Docker comes back, on a host with nothing configured ---"
run 132j 0 "Docker installed" docker
is 132k "$(dh_value)" "$DEFAULT_WS"

echo
echo "passed: $PASS   failed: $FAIL"
if [ "$FAIL" -ne 0 ]; then
    printf '\n'
    for f in "${FAILURES[@]}"; do printf '  FAIL %s\n' "$f"; done
    exit 1
fi
