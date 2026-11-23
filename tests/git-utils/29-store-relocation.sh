#!/usr/bin/env bash
# Fix 50-05 Phase 1: the store moves from ~/.repositories.json to
# ~/.config/git-utils/repositories.json, and the four states that leaves a
# host in -- old only, new only, both, neither -- are each pinned down.
#
# Migration is explicit: `setup` and `validate --fix` move the file, every
# other command refuses with a pointer. The both-exist state is never
# resolved automatically, from any entry point.
#
# Calls `git-utils setup`, so like 01-core this needs passwordless sudo: run
# it on the lab VM.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-reloc
git_global_setup

OLD="$(old_store)"
NEW="$(store)"

# a valid 1.1 store with one PUBLIC record -- no key files to be missing, so
# `validate` is judging the store, not the fixture. The key differs per call
# so a wrong merge between two stores would be visible.
seed_at() {
    local path="$1" key="${2:-r1}"
    mkdir -p "$(dirname "$path")"
    printf '{"schema":"1.1","repositories":{"%s":{"name":"n","org":"o","branch":"main","visibility":"public","foreign":false,"origin":"https://github.com/o/n.git","locations":[],"images":[],"date_created":"2026-01-01T00:00:00Z","date_updated":"2026-01-01T00:00:00Z"}}}\n' \
        "$key" > "$path"
}
# the pre-1.1 flat layout, for the move-and-convert case
seed_old_layout_at() {
    mkdir -p "$(dirname "$1")"
    printf '{"r2":{"name":"n","org":"o","branch":"main","visibility":"public","foreign":false,"origin":"https://github.com/o/n.git","locations":[]}}\n' > "$1"
}
# no config dir afterwards: whether the SCRIPT creates it, and with what
# mode, is part of what this suite checks
reset_state() { rm -rf "$HOME/.config" "$OLD" "$OLD".* ; seed_http_off; }

echo "=== 1. old only: setup moves it, backups and the stale lock follow ==="
reset_state
seed_at "$OLD"
echo bak > "$OLD.20260101T000000Z.bak"
: > "$OLD.lock"
run 0 "setup with an old-location store" setup
check "store now at the new path"      "$( [ -f "$NEW" ] && echo 1 || echo 0 )"
check "old path gone"                  "$( [ ! -e "$OLD" ] && echo 1 || echo 0 )"
check "record survived the move"       "$( rec_exists r1 && echo 1 || echo 0 )"
check "backup moved beside the store, leading dot dropped" \
    "$( [ -f "$NEW.20260101T000000Z.bak" ] && echo 1 || echo 0 )"
check "no backup left at the old path" "$( ls "$OLD".*.bak 2>/dev/null | grep -q . && echo 0 || echo 1 )"
check "stale old lock removed"         "$( [ ! -e "$OLD.lock" ] && echo 1 || echo 0 )"
check "setup said so"                  "$( printf '%s' "$LAST_OUT" | grep -q "moved $OLD" && echo 1 || echo 0 )"
check "config dir is 0700"             "$( [ "$(stat -c %a "$HOME/.config/git-utils")" = "700" ] && echo 1 || echo 0 )"

echo "=== 2. old only: validate --fix moves it and reports the move ==="
reset_state
seed_at "$OLD"
run 0 "validate --fix" validate --fix --output-format json
check "moved"                          "$( [ -f "$NEW" ] && [ ! -e "$OLD" ] && echo 1 || echo 0 )"
check "database status is Fixed"       "$( printf '%s' "$LAST_OUT" | jq -e '.database.status == "Fixed"' >/dev/null && echo 1 || echo 0 )"
check "description names the old path" "$( printf '%s' "$LAST_OUT" | jq -r '.database.description' | grep -q "Moved from $OLD" && echo 1 || echo 0 )"
check "stdout is one clean document"   "$( printf '%s' "$LAST_OUT" | jq -e 'type == "object"' >/dev/null && echo 1 || echo 0 )"

echo "=== 3. old only: validate without --fix reports, moves nothing ==="
reset_state
seed_at "$OLD"
run 1 "validate" validate --output-format json
check "not moved"                      "$( [ -f "$OLD" ] && [ ! -e "$NEW" ] && echo 1 || echo 0 )"
check "database Failed 1"              "$( printf '%s' "$LAST_OUT" | jq -e '.database.code == 1 and .database.status == "Failed"' >/dev/null && echo 1 || echo 0 )"
check "description points at --fix and setup" \
    "$( printf '%s' "$LAST_OUT" | jq -r '.database.description' | grep -q -- '--fix' && echo 1 || echo 0 )"

echo "=== 4. old only: a read command refuses with a pointer ==="
reset_state
seed_at "$OLD"
run 1 "repo list" repo list
check "not moved by a read"            "$( [ -f "$OLD" ] && [ ! -e "$NEW" ] && echo 1 || echo 0 )"
check "message names setup"            "$( printf '%s' "$LAST_ERR" | grep -q "git-utils setup" && echo 1 || echo 0 )"
check "message names the new path"     "$( printf '%s' "$LAST_ERR" | grep -q "$NEW" && echo 1 || echo 0 )"
run 1 "repo info" repo info r1
run 1 "repo status" repo status r1
run 1 "repo add would create a second store -- refused" repo add o/n2/main -n r9
check "no second store created"        "$( [ ! -e "$NEW" ] && echo 1 || echo 0 )"

echo "=== 5. both: setup refuses, names both, touches neither ==="
reset_state
seed_at "$OLD" r1
seed_at "$NEW" r2
old_sum="$(md5sum < "$OLD")"; new_sum="$(md5sum < "$NEW")"
run 1 "setup with both stores" setup
check "message names both files"       "$( printf '%s' "$LAST_ERR" | grep -q "$OLD" && printf '%s' "$LAST_ERR" | grep -q "$NEW" && echo 1 || echo 0 )"
check "old untouched"                  "$( [ "$(md5sum < "$OLD")" = "$old_sum" ] && echo 1 || echo 0 )"
check "new untouched"                  "$( [ "$(md5sum < "$NEW")" = "$new_sum" ] && echo 1 || echo 0 )"

echo "=== 6. both: every other entry point refuses the same way ==="
run 1 "repo list" repo list
check "same message from a read"       "$( printf '%s' "$LAST_ERR" | grep -q "delete the stale one" && echo 1 || echo 0 )"
run 1 "validate --fix" validate --fix --output-format json
check "validate reports it as database Failed 1" \
    "$( printf '%s' "$LAST_OUT" | jq -e '.database.code == 1' >/dev/null && echo 1 || echo 0 )"
check "validate --fix moved nothing"   "$( [ "$(md5sum < "$OLD")" = "$old_sum" ] && [ "$(md5sum < "$NEW")" = "$new_sum" ] && echo 1 || echo 0 )"

echo "=== 7. new only: everything is normal ==="
reset_state
seed_at "$NEW"
run 0 "repo list" repo list
check "lists the record"               "$( printf '%s' "$LAST_OUT" | grep -q r1 && echo 1 || echo 0 )"
run 0 "validate" validate --output-format json
run 0 "setup is a no-op for the store" setup
check "setup did not claim a move"     "$( printf '%s' "$LAST_OUT" | grep -q "moved" && echo 0 || echo 1 )"

echo "=== 8. neither: setup creates no store ==="
reset_state
run 0 "setup" setup
check "no store at either path"        "$( [ ! -e "$NEW" ] && [ ! -e "$OLD" ] && echo 1 || echo 0 )"

echo "=== 9. XDG_CONFIG_HOME is honoured ==="
reset_state
seed_at "$OLD"
XDG="$WORK/xdg"; rm -rf "$XDG"
XDG_CONFIG_HOME="$XDG" seed_http_off          # the service stays off there too
( cd "$WORK" && XDG_CONFIG_HOME="$XDG" bash "$GU" setup </dev/null >/dev/null 2>&1 ); rc=$?
check "setup under XDG_CONFIG_HOME -> 0" "$( [ "$rc" -eq 0 ] && echo 1 || echo 0 )"
check "store landed under XDG_CONFIG_HOME" "$( [ -f "$XDG/git-utils/repositories.json" ] && echo 1 || echo 0 )"
check "and not under ~/.config"        "$( [ ! -e "$NEW" ] && echo 1 || echo 0 )"
out="$(cd "$WORK" && XDG_CONFIG_HOME="$XDG" bash "$GU" repo list </dev/null 2>/dev/null)"
check "repo list reads it there"       "$( printf '%s' "$out" | grep -q r1 && echo 1 || echo 0 )"

echo "=== 10. the config directory is created by the script itself ==="
reset_state
rm -rf "$HOME/.config"
seed_at "$OLD"
run 0 "validate --fix with no ~/.config at all" validate --fix --output-format json
check "directory created"              "$( [ -d "$HOME/.config/git-utils" ] && echo 1 || echo 0 )"
check "mode 700"                       "$( [ "$(stat -c %a "$HOME/.config/git-utils")" = "700" ] && echo 1 || echo 0 )"
check "store moved into it"            "$( [ -f "$NEW" ] && echo 1 || echo 0 )"

echo "=== 11. backups after migration are written beside the new store ==="
reset_state
seed_old_layout_at "$OLD"
run 0 "validate --fix: move AND convert in one run" validate --fix --output-format json
check "converted"                      "$( jq -e '.schema == "1.1"' "$NEW" >/dev/null && echo 1 || echo 0 )"
check "description carries both repairs" \
    "$( printf '%s' "$LAST_OUT" | jq -r '.database.description' | grep -q "Moved from.*Converted to schema" && echo 1 || echo 0 )"
check "backup beside the new store"    "$( ls "$NEW".*.bak 2>/dev/null | grep -q . && echo 1 || echo 0 )"
check "no backup at the old path"      "$( ls "$OLD".*.bak 2>/dev/null | grep -q . && echo 0 || echo 1 )"
check "old path clean"                 "$( [ ! -e "$OLD" ] && echo 1 || echo 0 )"

echo "=== 12. env_get reproduces what systemd hands a process ==="
ENV="$WORK/t.env"
printf 'A=1 # trailing\nB="x y"\nC=%s\nD=\n# E=hidden\nE=1\nE=2\nF=$(touch %s/pwned)\n' "'q r'" "$WORK" > "$ENV"
eg() { gu_eval "env_get '$ENV' $1"; }
check "trailing comment is part of the value" "$( [ "$(eg A)" = "1 # trailing" ] && echo 1 || echo 0 )"
check "one layer of double quotes stripped"   "$( [ "$(eg B)" = "x y" ] && echo 1 || echo 0 )"
check "one layer of single quotes stripped"   "$( [ "$(eg C)" = "q r" ] && echo 1 || echo 0 )"
check "empty value is empty"                  "$( [ -z "$(eg D)" ] && echo 1 || echo 0 )"
check "last assignment wins, comment line ignored" "$( [ "$(eg E)" = "2" ] && echo 1 || echo 0 )"
check "missing key is empty"                  "$( [ -z "$(eg Z)" ] && echo 1 || echo 0 )"
check "a command substitution is data"        "$( [ "$(eg F)" = "\$(touch $WORK/pwned)" ] && echo 1 || echo 0 )"
check "and was never executed"                "$( [ ! -e "$WORK/pwned" ] && echo 1 || echo 0 )"

gu_total
