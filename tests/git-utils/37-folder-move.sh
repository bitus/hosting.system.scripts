#!/usr/bin/env bash
# Fix 50-06 Phase 3: `folder move` for an ordinary checkout.
# Spec cases 1-42, 134, 135.
#
# The command has two things to keep together -- where the folder is and
# where the record says it is -- and most of what is asserted here is that
# they never come apart:
#
#   * A refused move changed NOTHING. Every refusal is run through
#     `refused`, which hashes the source tree and the store before and
#     after; the exit code alone does not show that (case 14).
#   * "No containers" means none at all, not "none running". Case 18 stops
#     the containers without removing them and still expects 17; a command
#     built on `ps --status running` passes every other compose case.
#   * Across filesystems a move is a copy by an ordinary user. The cases
#     that refuse assert that NO DESTINATION EXISTS afterwards: that is
#     what separates the pre-check from mv's own failure, which leaves two
#     partial trees behind.
#   * A failure after the move puts the folder back (case 31).
#
# The compose cases need a docker daemon, the foreign-owner cases need
# passwordless sudo, the cross-filesystem cases need /dev/shm on another
# device. Each group skips out loud without what it needs.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# A run that was killed may have left its bind mount behind, and gu_init is
# about to `rm -rf` straight through it.
if mountpoint -q /tmp/gu-fmove/bind-mnt 2>/dev/null; then sudo -n umount /tmp/gu-fmove/bind-mnt; fi
gu_init /tmp/gu-fmove
git_global_setup

FROM="$WORK/from"; TO="$WORK/to"
SHM="/dev/shm/gu-fmove.$$"
mkdir -p "$FROM" "$TO"

HAVE_DOCKER=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then HAVE_DOCKER=1; fi
HAVE_SUDO=0
if sudo -n true 2>/dev/null; then HAVE_SUDO=1; fi
IS_ROOT=0
[ "$(id -u)" -ne 0 ] || IS_ROOT=1

down() {
    [ -d "$1" ] || return 0
    ( cd "$1" && docker compose --profile '*' down -v --remove-orphans >/dev/null 2>&1 ) || true
}
cleanup() {
    local n d
    if [ "$HAVE_DOCKER" -eq 1 ]; then
        for n in fm-up fm-prof fm-vol fm-never fm-bad fm-unreach; do
            for d in "$FROM/$n" "$TO/$n"; do down "$d"; done
        done
    fi
    if mountpoint -q "$WORK/bind-mnt" 2>/dev/null; then sudo -n umount "$WORK/bind-mnt"; fi
    # What a test made unwritable, or handed to another uid, comes back
    # before the next run's `rm -rf` meets it.
    if [ "$HAVE_SUDO" -eq 1 ]; then
        sudo chown -R "$(id -u):$(id -g)" "$WORK" "$SHM" 2>/dev/null
    fi
    chmod -R u+rwX "$WORK" "$SHM" 2>/dev/null
    rm -rf "$SHM"
    sbin_restore
}
trap cleanup EXIT

# --- helpers ---------------------------------------------------------------

# tree_hash <dir> -- names, modes, owners, types, link targets and contents.
# Relative paths, so the same tree hashes the same wherever it stands.
tree_hash() {
    ( cd "$1" 2>/dev/null \
        && { find . -printf '%p %m %U:%G %y %l\n' | LC_ALL=C sort
             find . -type f -exec sha256sum {} + 2>/dev/null | LC_ALL=C sort; } ) 2>/dev/null \
        | sha256sum | cut -d' ' -f1
}
store_hash() { sha256sum "$(store)" | cut -d' ' -f1; }
recorded()   { jq -e --arg k "$1" --arg p "$2" '.repositories[$k].locations | any(.path == $p)' "$(store)" >/dev/null 2>&1; }
yes_if()     { if "$@" >/dev/null 2>&1; then echo 1; else echo 0; fi; }
jtest()      { printf '%s' "$LAST_OUT" | jq -e "$@" >/dev/null 2>&1 && echo 1 || echo 0; }
err_has()    { grep -qF -- "$1" <<< "$LAST_ERR" && echo 1 || echo 0; }

# co <key> <name> -- a recorded checkout at $FROM/<name>
co() {
    ( cd "$WORK" && bash "$GU" repo clone "$1" "$FROM/$2" >/dev/null 2>&1 </dev/null ) \
        || { FAIL=$((FAIL+1)); echo "FAIL fixture: clone $1 to $FROM/$2"; }
}
# also_record <key> <path> -- a location the tool did not make itself
also_record() {
    store_patch --arg k "$1" --arg p "$2" \
        '.repositories[$k].locations |= ((. + [{path: $p}]) | unique_by(.path))'
}
forget() { store_patch --arg k "$1" --arg p "$2" '.repositories[$k].locations |= map(select(.path != $p))'; }

# refused <code> <label> <src> <args...> -- a move that must change nothing.
refused() {
    local code="$1" label="$2" src="$3"; shift 3
    local t0 s0
    t0="$(tree_hash "$src")"; s0="$(store_hash)"
    run "$code" "$label" "$@"
    check "14: $label -- source intact"        "$( [ "$(tree_hash "$src")" = "$t0" ] && echo 1 || echo 0 )"
    check "14: $label -- store byte-identical" "$( [ "$(store_hash)" = "$s0" ] && echo 1 || echo 0 )"
    check "14: $label -- no document"          "$( [ -z "$LAST_OUT" ] && echo 1 || echo 0 )"
}

echo "=== fixtures ==="
make_repo 1 mv1 mvorg mvrepo
printf '.env\n' > "$WORK/seed1/.gitignore"; echo hi > "$WORK/seed1/f"; push_seed 1
run 0 "add mv1" repo add mvorg/mvrepo/main -n mv1
make_repo 2 mv2 mvorg2 mvrepo2
printf '.env\n' > "$WORK/seed2/.gitignore"; echo hi > "$WORK/seed2/f"; push_seed 2
run 0 "add mv2" repo add mvorg2/mvrepo2/main -n mv2
make_repo 3 mv3 mvorg3 mvrepo3
echo hi > "$WORK/seed3/f"; push_seed 3
run 0 "add mv3" repo add mvorg3/mvrepo3/main -n mv3

echo "=== 1-2: arguments ==="
co mv1 a1
refused 2 "1: one argument" "$FROM/a1" folder move "$FROM/a1"
refused 2 "2: three arguments" "$FROM/a1" folder move "$FROM/a1" "$TO" "$TO"
run 2 "no arguments at all" folder move
refused 2 "an unknown flag" "$FROM/a1" folder move "$FROM/a1" "$TO" --force
refused 2 "an empty target root" "$FROM/a1" folder move "$FROM/a1" ""
# Every other folder command reads a missing path as the current folder.
# Here that would move whatever folder the shell is standing in.
T0="$(tree_hash "$FROM/a1")"
RC="$(cd "$FROM/a1" && bash "$GU" folder move "" "$TO" >/dev/null 2>&1 </dev/null; echo $?)"
check "an empty <path> -> 2" "$( [ "$RC" -eq 2 ] && echo 1 || echo 0 )"
check "and the folder the shell stood in did not move" \
    "$( [ -d "$FROM/a1" ] && [ ! -e "$TO/a1" ] && [ "$(tree_hash "$FROM/a1")" = "$T0" ] && echo 1 || echo 0 )"
run 0 "-h" folder move -h
check "help says what has to happen first" "$( grep -q 'docker compose down' <<< "$LAST_OUT" && echo 1 || echo 0 )"
check "help lists code 17" "$( grep -q '^  17 ' <<< "$LAST_OUT" && echo 1 || echo 0 )"

echo "=== 3-10: checks ==="
refused 5 "3: path does not exist" "$FROM/nosuch" folder move "$FROM/nosuch" "$TO"
mkdir -p "$WORK/unrec" && ( cd "$WORK/unrec" && git init -q && echo x > f && git add f && git commit -qm x )
refused 5 "4: a git folder no record lists" "$WORK/unrec" folder move "$WORK/unrec" "$TO"
check "4: and it says what to use instead" "$(err_has 'plain mv')"
refused 5 "5: target root does not exist" "$FROM/a1" folder move "$FROM/a1" "$WORK/noroot"
check "5: and it was not created" "$( [ ! -e "$WORK/noroot" ] && echo 1 || echo 0 )"
: > "$WORK/rootfile"
refused 5 "6: target root is a file" "$FROM/a1" folder move "$FROM/a1" "$WORK/rootfile"
if [ "$IS_ROOT" -eq 0 ]; then
    mkdir -p "$WORK/roroot"; chmod 555 "$WORK/roroot"
    refused 3 "7: target root not writable" "$FROM/a1" folder move "$FROM/a1" "$WORK/roroot"
    chmod 755 "$WORK/roroot"
else
    skip "7: target root not writable" "running as root"
fi
mkdir -p "$FROM/a1/inner"
refused 2 "8: target root inside the folder" "$FROM/a1" folder move "$FROM/a1" "$FROM/a1/inner"
refused 2 "8: target root IS the folder" "$FROM/a1" folder move "$FROM/a1" "$FROM/a1"
# An EMPTY directory at the destination is the one `mv -T` would silently
# replace, so it is the one that proves the pre-check is the guard.
mkdir -p "$TO/a1"
refused 4 "9: destination exists -- an empty directory, which mv -T would replace" "$FROM/a1" folder move "$FROM/a1" "$TO"
check "9: the empty directory is still there, still empty" \
    "$( [ -d "$TO/a1" ] && [ -z "$(ls -A "$TO/a1")" ] && echo 1 || echo 0 )"
rmdir "$TO/a1"; echo keep > "$TO/a1"
refused 4 "9: destination exists -- a file" "$FROM/a1" folder move "$FROM/a1" "$TO"
check "9: the file is untouched" "$( [ "$(cat "$TO/a1")" = "keep" ] && echo 1 || echo 0 )"
rm -f "$TO/a1"; ln -s /nonexistent/target "$TO/a1"
refused 4 "9: destination exists -- a dangling symlink is still in the way" "$FROM/a1" folder move "$FROM/a1" "$TO"
check "9: the symlink is untouched" "$( [ "$(readlink "$TO/a1")" = "/nonexistent/target" ] && echo 1 || echo 0 )"
rm -f "$TO/a1"
refused 4 "10: the folder is already in the target root" "$FROM/a1" folder move "$FROM/a1" "$FROM"
check "10: and it says so" "$(err_has 'already in')"

echo "=== writable, in the two places the description did not list ==="
if [ "$IS_ROOT" -eq 0 ]; then
    # The folder's own parent. Across filesystems mv would copy everything,
    # empty the source, and only then fail on the last directory.
    mkdir -p "$WORK/par"
    ( cd "$WORK" && bash "$GU" repo clone mv1 "$WORK/par/p1" >/dev/null 2>&1 </dev/null )
    chmod 555 "$WORK/par"
    refused 3 "the folder's parent is not writable" "$WORK/par/p1" folder move "$WORK/par/p1" "$TO"
    check "nothing arrived at the destination" "$( [ ! -e "$TO/p1" ] && echo 1 || echo 0 )"
    chmod 755 "$WORK/par"
    # The store. The record is written AFTER the move; a store that plainly
    # cannot be written must be found out before, not by moving and moving back.
    chmod 500 "$HOME/.config/git-utils"
    refused 3 "31: the store's folder is not writable" "$FROM/a1" folder move "$FROM/a1" "$TO"
    check "31: refused BEFORE the move -- nothing had to be moved back" \
        "$( [ "$(err_has 'moved back')" = "0" ] && [ ! -e "$TO/a1" ] && echo 1 || echo 0 )"
    chmod 700 "$HOME/.config/git-utils"
else
    skip "unwritable parent, unwritable store" "running as root"
fi

echo "=== 13: a submodule ==="
co mv1 sup
( cd "$FROM/sup" && git -c protocol.file.allow=always submodule add -q "$WORK/bare1.git" sub >/dev/null 2>&1 )
check "13: fixture -- sub/.git is a file" "$( [ -f "$FROM/sup/sub/.git" ] && echo 1 || echo 0 )"
also_record mv1 "$FROM/sup/sub"
refused 6 "13: submodule checkout" "$FROM/sup/sub" folder move "$FROM/sup/sub" "$TO"
check "13: and it names the way out" "$(err_has 'superproject')"
forget mv1 "$FROM/sup/sub"

echo "=== 24, 28, 33, 37: the move, on one filesystem ==="
co mv2 c1
echo "TOKEN=secret" > "$FROM/c1/.env"; chmod 600 "$FROM/c1/.env"
printf '#!/bin/sh\n' > "$FROM/c1/run.sh"; chmod 755 "$FROM/c1/run.sh"
mkdir -p "$FROM/c1/data/deep"; echo payload > "$FROM/c1/data/deep/file"; chmod 640 "$FROM/c1/data/deep/file"
C0="$(git -C "$FROM/c1" rev-parse HEAD)"
check "33: fixture -- .env is ignored by git" "$(yes_if git -C "$FROM/c1" check-ignore -q .env)"
H0="$(tree_hash "$FROM/c1")"
run 0 "24: same filesystem -> 0" folder move "$FROM/c1" "$TO" --output-format json
check "24: the folder is at the destination" "$( [ -d "$TO/c1/.git" ] && echo 1 || echo 0 )"
check "24: and gone from where it was" "$( [ ! -e "$FROM/c1" ] && echo 1 || echo 0 )"
check "37: the document is exactly {repo, from, path, status}" "$(jtest 'keys_unsorted == ["repo","from","path","status"]')"
check "37: with the key, the old path and the new" \
    "$(jtest --arg f "$FROM/c1" --arg p "$TO/c1" '.repo == "mv2" and .from == $f and .path == $p')"
check "37: status Ok, Moved" "$(jtest '.status == {code: 0, status: "Ok", description: "Moved"}')"
check "33: modes, the ignored .env and every byte carried over" "$( [ "$(tree_hash "$TO/c1")" = "$H0" ] && echo 1 || echo 0 )"
check "33: .env is still 600" "$( [ "$(stat -c %a "$TO/c1/.env")" = "600" ] && echo 1 || echo 0 )"
check "28: the old path is gone from the record" "$( recorded mv2 "$FROM/c1" && echo 0 || echo 1 )"
check "28: the new path is in it" "$(yes_if recorded mv2 "$TO/c1")"
check "28: and it is the only location" "$( [ "$(loc_count mv2)" = "1" ] && echo 1 || echo 0 )"
check "28: other records were not touched" "$(yes_if recorded mv1 "$FROM/a1")"

echo "=== 34-36: the tool carries on at the new path ==="
run 0 "34: folder status on the new path -> 0" folder status "$TO/c1" --output-format json
check "34: healthy" "$(jtest '.status.code == 0')"
check "34: same commit" "$(jtest --arg c "$C0" '.commit == $c')"
run 0 "35: folder repo on the new path" folder repo "$TO/c1"
check "35: names the key" "$( [ "$LAST_OUT" = "mv2" ] && echo 1 || echo 0 )"
run 5 "35: folder repo on the old path -> 5" folder repo "$FROM/c1"
echo new > "$WORK/seed2/g"; push_seed 2
run 0 "36: repo update afterwards -> 0" repo update mv2
check "36: it updated the folder where it now is" "$( [ -f "$TO/c1/g" ] && echo 1 || echo 0 )"
check "36: and did not bring the old path back" "$( [ ! -e "$FROM/c1" ] && echo 1 || echo 0 )"

echo "=== 11, 12, 38: how the folder is named ==="
co mv1 b1
OUT11="$(cd "$FROM/b1" && bash "$GU" folder move . "$TO" 2>/dev/null </dev/null)"; RC11=$?
check "11: '.' -> 0" "$( [ "$RC11" -eq 0 ] && echo 1 || echo 0 )"
check "11: resolved to the folder the shell stood in" "$( [ -d "$TO/b1/.git" ] && [ ! -e "$FROM/b1" ] && echo 1 || echo 0 )"
check "38: plain output is the new path and nothing else" "$( [ "$OUT11" = "$TO/b1" ] && echo 1 || echo 0 )"
check "38: which is what makes cd \"\$(...)\" work" "$( [ -d "$OUT11" ] && echo 1 || echo 0 )"
co mv1 b2
run 0 "12: a trailing slash" folder move "$FROM/b2/" "$TO"
check "12: same record found, folder moved" "$( recorded mv1 "$TO/b2" && [ -d "$TO/b2" ] && echo 1 || echo 0 )"
co mv1 b3
ln -s "$FROM/b3" "$WORK/link-b3"
run 0 "12: through a symlink" folder move "$WORK/link-b3" "$TO" --output-format json
check "12: the real folder moved, under its own name" "$( [ -d "$TO/b3/.git" ] && [ ! -e "$TO/link-b3" ] && echo 1 || echo 0 )"
check "12: 'from' is the real path, not the link" "$(jtest --arg f "$FROM/b3" '.from == $f')"
co mv1 b4
mkdir -p "$WORK/realroot"; ln -s "$WORK/realroot" "$WORK/linkroot"
run 0 "a target root given through a symlink" folder move "$FROM/b4" "$WORK/linkroot" --output-format json
check "the record holds the real path" \
    "$( recorded mv1 "$WORK/realroot/b4" && [ "$(jtest --arg p "$WORK/realroot/b4" '.path == $p')" = "1" ] && echo 1 || echo 0 )"
co mv1 b5
RC="$(cd "$FROM" && bash "$GU" folder move b5 ../to >/dev/null 2>&1 </dev/null; echo $?)"
check "relative arguments -> 0, and recorded absolute" "$( [ "$RC" -eq 0 ] && recorded mv1 "$TO/b5" && echo 1 || echo 0 )"
co mv1 b6
run 0 "yaml output" folder move "$FROM/b6" "$TO" --output-format yaml
check "yaml carries the path" "$( grep -qx "path: $TO/b6" <<< "$LAST_OUT" && echo 1 || echo 0 )"

echo "=== 29-30: two locations, and the order they are listed in ==="
co mv3 k1; co mv3 k2
run 0 "29: move one of two" folder move "$FROM/k1" "$TO"
check "29: the other is unchanged" "$(yes_if recorded mv3 "$FROM/k2")"
check "29: two locations still" "$( [ "$(loc_count mv3)" = "2" ] && echo 1 || echo 0 )"
check "29: the array is still sorted" \
    "$( jq -e '.repositories.mv3.locations | map(.path) | . == sort' "$(store)" >/dev/null 2>&1 && echo 1 || echo 0 )"
# from/k1 sorted before from/k2; to/k1 sorts after it. The moved folder was
# index 0 and is now index 1.
run 0 "30: repo folders after the move" repo folders mv3 --output-format json
check "30: the indexes follow the new order" \
    "$(jtest --arg a "$FROM/k2" --arg b "$TO/k1" 'map([.index, .path]) == [[0, $a], [1, $b]]')"

echo "=== 32: the store helper on its own ==="
S0="$(store_hash)"
gu_eval 'repos_locations_move mv3 /gone/before/the/write /brand/new' >/dev/null 2>&1; RC=$?
check "32: an old path that has vanished -> the new one is added" \
    "$( [ "$RC" -eq 0 ] && recorded mv3 /brand/new && [ "$(loc_count mv3)" = "3" ] && echo 1 || echo 0 )"
forget mv3 /brand/new
check "32: (fixture restored)" "$( [ "$(store_hash)" = "$S0" ] && echo 1 || echo 0 )"
gu_eval 'repos_locations_move nosuchkey /a /b' >/dev/null 2>&1; RC=$?
check "a record that has vanished -> 1, and none is conjured up" \
    "$( [ "$RC" -eq 1 ] && [ "$(store_hash)" = "$S0" ] && echo 1 || echo 0 )"
store_patch '.repositories.mv3.locations += [{path: "/x/old", note: "kept"}]'
gu_eval 'repos_locations_move mv3 /x/old /x/new' >/dev/null 2>&1
check "an entry is rewritten in place: what sits beside 'path' moves with it" \
    "$( jq -e '.repositories.mv3.locations | any(. == {path: "/x/new", note: "kept"})' "$(store)" >/dev/null 2>&1 && echo 1 || echo 0 )"
forget mv3 /x/new

echo "=== 31: the record cannot be written after the move ==="
co mv1 r1
T0="$(tree_hash "$FROM/r1")"; S0="$(store_hash)"
# Another command holds the store for longer than this one will wait.
( flock 9; sleep 14 ) 9>"$(store).lock" &
HOLDER=$!
sleep 0.5
T_START=$SECONDS
run 3 "31: the store is locked for longer than the wait -> 3" folder move "$FROM/r1" "$TO"
T_TOOK=$((SECONDS - T_START))
wait "$HOLDER" 2>/dev/null
check "31: it waited for the lock before giving up" "$( [ "$T_TOOK" -ge 9 ] && echo 1 || echo 0 )"
check "31: the folder is back where it was, unchanged" \
    "$( [ -d "$FROM/r1" ] && [ "$(tree_hash "$FROM/r1")" = "$T0" ] && echo 1 || echo 0 )"
check "31: nothing is left at the destination" "$( [ ! -e "$TO/r1" ] && echo 1 || echo 0 )"
check "31: the store is byte-identical" "$( [ "$(store_hash)" = "$S0" ] && echo 1 || echo 0 )"
check "31: it says the folder was moved back" "$(err_has 'moved back')"
check "31: no document" "$( [ -z "$LAST_OUT" ] && echo 1 || echo 0 )"
run 0 "31: and once the lock is free the same move goes through" folder move "$FROM/r1" "$TO"

# The move back failing too: the one state the command cannot repair, so
# the one it has to describe exactly. mv is replaced by a function that
# works once and then refuses.
co mv1 r2
S0="$(store_hash)"
OUT="$(gu_eval '
repos_locations_move() { return 1; }
mv() {
    if [ -e "'"$WORK"'/mv-once" ]; then echo "mv: refused by the test" >&2; return 1; fi
    : > "'"$WORK"'/mv-once"
    command mv "$@"
}
cmd_folder_move "'"$FROM"'/r2" "'"$TO"'"' 2>"$WORK/err.log")"; RC=$?
check "31: write failed AND move back failed -> 3" "$( [ "$RC" -eq 3 ] && echo 1 || echo 0 )"
check "31: the message names where the folder is and what the record says" \
    "$( grep -qF "the folder is at $TO/r2" "$WORK/err.log" && grep -qF "record still says $FROM/r2" "$WORK/err.log" && echo 1 || echo 0 )"
check "31: and both statements are true" \
    "$( [ -d "$TO/r2" ] && [ ! -e "$FROM/r2" ] && [ "$(store_hash)" = "$S0" ] && echo 1 || echo 0 )"
check "31: no document" "$( [ -z "$OUT" ] && echo 1 || echo 0 )"
mv "$TO/r2" "$FROM/r2"

echo "=== 39-42: git worktrees ==="
# What a move does to a linked worktree when nothing repairs it -- the
# reason the command runs `git worktree repair` at all.
co mv1 w0
git -C "$FROM/w0" worktree add -q "$FROM/w0-linked" -b w0b >/dev/null 2>&1
mv "$FROM/w0" "$TO/w0"
git -C "$FROM/w0-linked" status >/dev/null 2>&1; RC=$?
check "40: (why) a main worktree moved by plain mv breaks its linked one: 128" "$( [ "$RC" -eq 128 ] && echo 1 || echo 0 )"
forget mv1 "$FROM/w0"

co mv1 w1
git -C "$FROM/w1" worktree add -q "$FROM/w1-linked" -b w1b >/dev/null 2>&1
also_record mv1 "$FROM/w1-linked"
run 0 "39: a linked worktree moved -> 0" folder move "$FROM/w1-linked" "$TO"
check "39: the main repository lists it at the new path" \
    "$( git -C "$FROM/w1" worktree list --porcelain | grep -qxF "worktree $TO/w1-linked" && echo 1 || echo 0 )"
check "39: and no longer at the old one" \
    "$( git -C "$FROM/w1" worktree list --porcelain | grep -qxF "worktree $FROM/w1-linked" && echo 0 || echo 1 )"
check "39: the moved worktree works" "$(yes_if git -C "$TO/w1-linked" status)"
run 0 "40: the main worktree, which has a linked one, moved -> 0" folder move "$FROM/w1" "$TO"
check "40: the linked one works again" "$(yes_if git -C "$TO/w1-linked" status)"
check "40: and points at the main repository's new place" \
    "$( [ "$(git -C "$TO/w1-linked" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" = "$TO/w1/.git" ] && echo 1 || echo 0 )"

REAL_GIT="$(command -v git)"
mkdir -p "$WORK/gitbin"
cat > "$WORK/gitbin/git" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/git-calls.log"
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$WORK/gitbin/git"
co mv1 w3
: > "$WORK/git-calls.log"
PATH="$WORK/gitbin:$PATH" run 0 "41: a main worktree with no linked ones -> 0" folder move "$FROM/w3" "$TO"
check "41: (the wrapper was really in use)" "$( grep -q 'worktree list' "$WORK/git-calls.log" && echo 1 || echo 0 )"
check "41: worktree repair was not run" "$( grep -q 'worktree repair' "$WORK/git-calls.log" && echo 0 || echo 1 )"

if [ "$IS_ROOT" -eq 0 ]; then
    co mv1 w4
    git -C "$FROM/w4" worktree add -q "$FROM/w4-linked" -b w4b >/dev/null 2>&1
    also_record mv1 "$FROM/w4-linked"
    chmod -R a-w "$FROM/w4/.git/worktrees"
    run 10 "42: the repair fails -> 10" folder move "$FROM/w4-linked" "$TO" --output-format json
    check "42: the folder is moved" "$( [ -d "$TO/w4-linked" ] && [ ! -e "$FROM/w4-linked" ] && echo 1 || echo 0 )"
    check "42: the record is updated" \
        "$( recorded mv1 "$TO/w4-linked" && ! recorded mv1 "$FROM/w4-linked" && echo 1 || echo 0 )"
    check "42: a document, because the folder did move -- status 10, the new path" \
        "$(jtest --arg p "$TO/w4-linked" '.path == $p and .status.code == 10 and .status.status == "Failed"')"
    check "42: stderr names the command to run by hand" "$(err_has "git -C $TO/w4-linked worktree repair")"
    chmod -R u+w "$FROM/w4/.git/worktrees"
    check "42: and that command, once it can write, is the whole remedy" \
        "$( git -C "$TO/w4-linked" worktree repair >/dev/null 2>&1 \
            && git -C "$FROM/w4" worktree list --porcelain | grep -qxF "worktree $TO/w4-linked" && echo 1 || echo 0 )"
else
    skip "42: the repair fails" "running as root"
fi

echo "=== 15: not a compose project ==="
mkdir -p "$WORK/nodocker"
cat > "$WORK/nodocker/docker" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/docker-calls.log"
exit 1
EOF
chmod +x "$WORK/nodocker/docker"
co mv1 d0
rm -f "$WORK/docker-calls.log"
PATH="$WORK/nodocker:$PATH" run 0 "15: a folder with no compose file -> moved" folder move "$FROM/d0" "$TO"
check "15: docker was never asked" "$( [ ! -e "$WORK/docker-calls.log" ] && echo 1 || echo 0 )"
# The same wrapper, a compose file: now it IS asked, fails, and that is 1.
co mv1 d1
printf 'services:\n  app:\n    image: alpine:3.20\n' > "$FROM/d1/compose.yml"
PATH="$WORK/nodocker:$PATH" refused 1 "21: docker cannot answer -> 1" "$FROM/d1" folder move "$FROM/d1" "$TO"
check "15: (and with a compose file the same wrapper was asked)" "$( [ -s "$WORK/docker-calls.log" ] && echo 1 || echo 0 )"

echo "=== 16-23: a compose project ==="
if [ "$HAVE_DOCKER" -eq 1 ]; then
    plain_yml() {
        cat > "$1/compose.yml" <<'YML'
services:
  app:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sleep 600
YML
    }
    # mv, wrapped to say who started it. The compose question runs under a
    # deadline; the move must not -- a copy killed halfway is the outcome
    # every check exists to prevent.
    REAL_MV="$(command -v mv)"
    mkdir -p "$WORK/mvbin"
    cat > "$WORK/mvbin/mv" <<EOF
#!/bin/sh
ps -o comm= -p \$PPID >> "$WORK/mv-parent.log"
exec "$REAL_MV" "\$@"
EOF
    chmod +x "$WORK/mvbin/mv"

    co mv1 fm-never; plain_yml "$FROM/fm-never"
    : > "$WORK/mv-parent.log"
    PATH="$WORK/mvbin:$PATH" run 0 "16: a compose project that was never started -> moved" folder move "$FROM/fm-never" "$TO"
    check "16: it is at the destination" "$( [ -f "$TO/fm-never/compose.yml" ] && echo 1 || echo 0 )"
    check "the move was started by the script itself" "$( grep -qx 'bash' "$WORK/mv-parent.log" && echo 1 || echo 0 )"
    check "and never by timeout: the deadline does not reach mv" "$( grep -q 'timeout' "$WORK/mv-parent.log" && echo 0 || echo 1 )"

    co mv1 fm-up; plain_yml "$FROM/fm-up"
    ( cd "$FROM/fm-up" && docker compose up -d --quiet-pull >/dev/null 2>&1 )
    refused 17 "17: containers running" "$FROM/fm-up" folder move "$FROM/fm-up" "$TO"
    check "17: it names the remedy" "$(err_has 'docker compose down')"
    ( cd "$FROM/fm-up" && docker compose stop >/dev/null 2>&1 )
    check "18: fixture -- nothing is running, but the container still exists" \
        "$( [ -z "$(cd "$FROM/fm-up" && docker compose ps --status running -q 2>/dev/null)" ] \
            && [ -n "$(cd "$FROM/fm-up" && docker compose ps -a -q 2>/dev/null)" ] && echo 1 || echo 0 )"
    refused 17 "18: containers stopped, not removed" "$FROM/fm-up" folder move "$FROM/fm-up" "$TO"
    ( cd "$FROM/fm-up" && docker compose down >/dev/null 2>&1 )
    run 0 "19: after docker compose down -> moved" folder move "$FROM/fm-up" "$TO"
    check "19: it is at the destination" "$( [ -f "$TO/fm-up/compose.yml" ] && [ ! -e "$FROM/fm-up" ] && echo 1 || echo 0 )"

    co mv1 fm-prof
    cat > "$FROM/fm-prof/compose.yml" <<'YML'
services:
  app:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sleep 600
  extra:
    image: alpine:3.20
    stop_grace_period: 1s
    profiles: [tools]
    command: sleep 600
YML
    ( cd "$FROM/fm-prof" && docker compose --profile tools up -d --quiet-pull extra >/dev/null 2>&1 )
    check "20: fixture -- only the profiled service has a container" \
        "$( [ "$(cd "$FROM/fm-prof" && docker compose --profile '*' ps -a --format '{{.Service}}' 2>/dev/null)" = "extra" ] && echo 1 || echo 0 )"
    refused 17 "20: a container of a profiled service only" "$FROM/fm-prof" folder move "$FROM/fm-prof" "$TO"
    down "$FROM/fm-prof"

    co mv1 fm-unreach; plain_yml "$FROM/fm-unreach"
    DOCKER_HOST=unix:///nonexistent.sock refused 1 "21: docker daemon unreachable" "$FROM/fm-unreach" folder move "$FROM/fm-unreach" "$TO"

    co mv1 fm-bad
    printf 'services: [\n' > "$FROM/fm-bad/compose.yml"
    refused 1 "22: unparseable compose file" "$FROM/fm-bad" folder move "$FROM/fm-bad" "$TO"

    # The compose question is bounded. A docker that never answers must cost
    # the deadline, not forever -- asked of the helper directly, since the
    # command's own deadline is a minute.
    REAL_DOCKER="$(command -v docker)"
    mkdir -p "$WORK/slowbin"
    cat > "$WORK/slowbin/docker" <<EOF
#!/bin/sh
case " \$* " in *" ps "*) sleep 30 ;; esac
exec "$REAL_DOCKER" "\$@"
EOF
    chmod +x "$WORK/slowbin/docker"
    T_START=$SECONDS
    RC="$(gu_eval 'PATH="'"$WORK"'/slowbin:$PATH"; deadline_set 3; rc=0; compose_has_containers "'"$TO"'/fm-never" || rc=$?; echo "$rc"' 2>/dev/null)"
    check "a docker that does not answer in time -> 'cannot be determined'" "$( [ "$RC" = "2" ] && echo 1 || echo 0 )"
    check "and it gave up at the deadline, not after docker's thirty seconds" "$( [ $((SECONDS - T_START)) -lt 15 ] && echo 1 || echo 0 )"

    # 23: what the whole command is for. The marker is written once, on the
    # volume's first use, so reading the same value back after the move
    # means the same volume -- the project name alone would prove less.
    co mv1 fm-vol
    mkdir -p "$FROM/fm-vol/bind"
    cat > "$FROM/fm-vol/compose.yml" <<'YML'
services:
  app:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sh -c '[ -e /data/marker ] || date +%s%N > /data/marker; sleep 600'
    volumes:
      - data:/data
      - ./bind:/bind
volumes:
  data:
YML
    ( cd "$FROM/fm-vol" && docker compose up -d --quiet-pull >/dev/null 2>&1 )
    sleep 2
    M0="$(cd "$FROM/fm-vol" && docker compose exec -T app cat /data/marker 2>/dev/null)"
    check "23: fixture -- the volume holds a marker" "$( [ -n "$M0" ] && echo 1 || echo 0 )"
    ( cd "$FROM/fm-vol" && docker compose down >/dev/null 2>&1 )
    run 0 "23: down, then move -> 0" folder move "$FROM/fm-vol" "$TO"
    ( cd "$TO/fm-vol" && docker compose up -d >/dev/null 2>&1 )
    sleep 2
    CID="$(cd "$TO/fm-vol" && docker compose ps -q app 2>/dev/null)"
    check "23: up -d in the new folder: the same project name" \
        "$( [ "$(docker inspect "$CID" --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null)" = "fm-vol" ] && echo 1 || echo 0 )"
    check "23: the named volume is still attached -- the marker written before the move" \
        "$( [ "$(cd "$TO/fm-vol" && docker compose exec -T app cat /data/marker 2>/dev/null)" = "$M0" ] && echo 1 || echo 0 )"
    check "23: the relative bind mount followed the folder" \
        "$( docker inspect "$CID" --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' 2>/dev/null | grep -qxF "$TO/fm-vol/bind" && echo 1 || echo 0 )"
    check "23: and docker did not recreate the old path" "$( [ ! -e "$FROM/fm-vol" ] && echo 1 || echo 0 )"
    down "$TO/fm-vol"
else
    skip "16-23: the compose cases" "no docker daemon"
fi

echo "=== 25-27, 134, 135: across filesystems ==="
mkdir -p "$SHM" 2>/dev/null
if [ -d "$SHM" ] && [ "$(stat -c %d "$SHM")" != "$(stat -c %d "$FROM")" ]; then
    co mv1 x1
    echo "TOKEN=secret" > "$FROM/x1/.env"; chmod 600 "$FROM/x1/.env"
    printf '#!/bin/sh\n' > "$FROM/x1/run.sh"; chmod 755 "$FROM/x1/run.sh"
    ln -s /nonexistent/target "$FROM/x1/dangling"
    ln -s f "$FROM/x1/relative"
    H0="$(tree_hash "$FROM/x1")"
    run 0 "25: across filesystems -> 0" folder move "$FROM/x1" "$SHM" --output-format json
    check "25: the folder is at the destination, gone from the source" \
        "$( [ -d "$SHM/x1/.git" ] && [ ! -e "$FROM/x1" ] && echo 1 || echo 0 )"
    check "25: the notice that this is a copy is on stderr" "$(err_has 'another filesystem')"
    check "25: and stdout is still only the document" "$(jtest --arg p "$SHM/x1" '.path == $p')"
    check "25: the record names the new path" "$(yes_if recorded mv1 "$SHM/x1")"
    check "33: modes, the ignored .env and every byte survived the copy" \
        "$( [ "$(tree_hash "$SHM/x1")" = "$H0" ] && echo 1 || echo 0 )"
    check "135: a dangling symlink did not stop the move, and came over as it was" \
        "$( [ -L "$SHM/x1/dangling" ] && [ "$(readlink "$SHM/x1/dangling")" = "/nonexistent/target" ] && echo 1 || echo 0 )"
    check "the moved checkout is a working git repository" "$(yes_if git -C "$SHM/x1" status)"

    # A failure after a cross-filesystem move is a second copy, back.
    co mv1 x5
    T0="$(tree_hash "$FROM/x5")"; S0="$(store_hash)"
    gu_eval 'repos_locations_move() { return 1; }
cmd_folder_move "'"$FROM"'/x5" "'"$SHM"'"' >/dev/null 2>"$WORK/err.log"; RC=$?
    check "31: across filesystems, the write fails -> 3" "$( [ "$RC" -eq 3 ] && echo 1 || echo 0 )"
    check "31: the folder was copied back whole" "$( [ "$(tree_hash "$FROM/x5")" = "$T0" ] && echo 1 || echo 0 )"
    check "31: nothing left on the other filesystem, store untouched" \
        "$( [ ! -e "$SHM/x5" ] && [ "$(store_hash)" = "$S0" ] && echo 1 || echo 0 )"

    if [ "$IS_ROOT" -eq 0 ]; then
        co mv1 x2
        echo s > "$FROM/x2/secret"; chmod 000 "$FROM/x2/secret"
        refused 3 "26: a file of my own with mode 000" "$FROM/x2" folder move "$FROM/x2" "$SHM"
        check "26: the message names the file" "$(err_has "$FROM/x2/secret")"
        check "26: refused before anything was copied -- no destination exists" "$( [ ! -e "$SHM/x2" ] && echo 1 || echo 0 )"
        chmod 600 "$FROM/x2/secret"
        run 0 "26: and with the file readable the same move goes through" folder move "$FROM/x2" "$SHM"

        # Mine, readable -- and mv would copy all of it, then fail to unlink
        # what is inside: two trees, the source half removed.
        co mv1 x3
        mkdir -p "$FROM/x3/ro"; echo x > "$FROM/x3/ro/f"; chmod 555 "$FROM/x3/ro"
        refused 3 "a folder of my own that I cannot write to" "$FROM/x3" folder move "$FROM/x3" "$SHM"
        check "the message names the folder" "$(err_has "$FROM/x3/ro")"
        check "no destination exists" "$( [ ! -e "$SHM/x3" ] && echo 1 || echo 0 )"
        chmod 755 "$FROM/x3/ro"
    else
        skip "26: unreadable and unwritable content" "running as root"
    fi

    if [ "$HAVE_SUDO" -eq 1 ] && [ "$IS_ROOT" -eq 0 ]; then
        # A database's data directory: readable by anyone, owned by the
        # container's user. Readable is exactly why a readability test
        # would let it through.
        co mv1 x4
        mkdir -p "$FROM/x4/pg"; echo data > "$FROM/x4/pg/base"
        sudo chown -R 999:999 "$FROM/x4/pg"
        check "134: fixture -- readable, and not mine" \
            "$( [ -r "$FROM/x4/pg/base" ] && [ "$(stat -c %u "$FROM/x4/pg/base")" = "999" ] && echo 1 || echo 0 )"
        refused 3 "134: content readable but owned by another uid" "$FROM/x4" folder move "$FROM/x4" "$SHM"
        check "134: the message names the first such path" "$(err_has "$FROM/x4/pg")"
        check "134: and the sudo route" "$(err_has 'sudo mv')"
        check "134: refused before anything was copied -- no destination exists" "$( [ ! -e "$SHM/x4" ] && echo 1 || echo 0 )"
        # One file of theirs in a folder of MINE. Nothing else catches this
        # one -- the folder is writable, the file readable -- and it is the
        # quiet one: mv would succeed, having made me the owner.
        co mv1 x6
        echo data > "$FROM/x6/theirs"; sudo chown 999:999 "$FROM/x6/theirs"
        refused 3 "134: a single file owned by another uid, in a folder of my own" "$FROM/x6" folder move "$FROM/x6" "$SHM"
        check "134: the message names that file" "$(err_has "$FROM/x6/theirs")"
        check "134: no destination exists" "$( [ ! -e "$SHM/x6" ] && echo 1 || echo 0 )"
        # Two mounts of ONE filesystem. The device numbers are equal, and a
        # move between them is still a copy -- rename(2) fails with EXDEV. A
        # test on the device number alone calls this a rename and skips
        # every safeguard above.
        mkdir -p "$WORK/bind-real" "$WORK/bind-mnt"
        if sudo mount --bind "$WORK/bind-real" "$WORK/bind-mnt" 2>/dev/null; then
            check "fixture -- the bind mount has the source's device number" \
                "$( [ "$(stat -c %d "$WORK/bind-mnt")" = "$(stat -c %d "$FROM")" ] && echo 1 || echo 0 )"
            co mv1 x7
            echo data > "$FROM/x7/theirs"; sudo chown 999:999 "$FROM/x7/theirs"
            refused 3 "into a bind mount of the same disk: still a copy, so still refused" "$FROM/x7" folder move "$FROM/x7" "$WORK/bind-mnt"
            check "no destination exists" "$( [ ! -e "$WORK/bind-mnt/x7" ] && echo 1 || echo 0 )"
            co mv1 x8
            I0="$(stat -c %i "$FROM/x8/f")"
            run 0 "a clean checkout moves across the bind mount" folder move "$FROM/x8" "$WORK/bind-mnt"
            check "fixture -- that really was a copy: the file has a new inode" \
                "$( [ "$(stat -c %i "$WORK/bind-mnt/x8/f")" != "$I0" ] && echo 1 || echo 0 )"
            check "and it was announced as one" "$(err_has 'this is a copy')"
            check "recorded at the new path" "$(yes_if recorded mv1 "$WORK/bind-mnt/x8")"
            sudo umount "$WORK/bind-mnt"
        else
            skip "a bind mount of the same filesystem" "mount --bind refused"
        fi
        # The same tree on the same filesystem is a rename, and does not care.
        run 0 "27: the same tree, same filesystem -> moved" folder move "$FROM/x4" "$TO"
        check "27: ownership is unchanged" \
            "$( [ "$(stat -c %u:%g "$TO/x4/pg/base")" = "999:999" ] && [ "$(stat -c %u "$TO/x4/pg")" = "999" ] && echo 1 || echo 0 )"
    else
        skip "134, 27: content owned by another uid" "no passwordless sudo"
    fi
else
    skip "25-27, 134, 135: across filesystems" "/dev/shm is absent or on the same device"
fi

echo "=== nothing was left behind ==="
check "no stray temporary file beside the store" \
    "$( [ -z "$(find "$HOME/.config/git-utils" -maxdepth 1 -name 'repositories.json.??????' 2>/dev/null)" ] && echo 1 || echo 0 )"
run 0 "the store is still valid" repo list

gu_total
