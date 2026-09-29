#!/usr/bin/env bash
# Fix 50-05 Phase 4: `folder status` gains `commit` and `pinned_ref`, and
# `update_available` follows the pin.
#
# The property under test is that update_available answers "would folder
# update change anything" for every shape of target, WITHOUT fetching. A
# pinned tag is therefore asked of the remote -- the same way the branch
# head already is -- so a tag force-moved upstream shows as an update while
# .git stays byte-identical. And a pin that cannot be resolved is an unknown
# reported as Failed, never as "no update": false is this field's one
# forbidden answer.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-spin
git_global_setup

f()       { printf '%s' "$LAST_OUT" | jq -r "$1" 2>/dev/null; }
head_of() { git -C "$1" rev-parse HEAD; }
refs_sum(){ ( cd "$1/.git" && { find refs -type f | sort | xargs md5sum; cat packed-refs 2>/dev/null; } | md5sum ); }
A="$WORK/a"; PUB="$WORK/pub"

echo "=== fixtures ==="
make_repo 1 sp1 sporg sprepo
printf 'one\n' > "$WORK/seed1/f"; push_seed 1
run 0 "add sp1" repo add sporg/sprepo/main -n sp1
run 0 "clone A" repo clone sp1 "$A"
git clone -q "$WORK/bare1.git" "$PUB"
( cd "$PUB" && git config user.email t@t && git config user.name t )
publish() { echo "$1" >> "$PUB/f"; ( cd "$PUB" && git add -A && git commit -qm "$1" && git push -q origin main ); }
tag_at()  { ( cd "$PUB" && git tag -a "$1" -m "$1" "${2:-HEAD}" && git push -q origin "refs/tags/$1" ); }
publish two;   C2="$(git -C "$PUB" rev-parse HEAD)"; tag_at v2 "$C2"
publish three; C3="$(git -C "$PUB" rev-parse HEAD)"; tag_at v3 "$C3"
( cd "$PUB" && git tag lw3 "$C3" && git push -q origin refs/tags/lw3 )
publish four;  C4="$(git -C "$PUB" rev-parse HEAD)"

echo "=== 33/35: commit is HEAD; unpinned means pinned_ref null and the branch comparison ==="
run 0 "folder status, behind, unpinned -> 0" folder status "$A" --output-format json
check "commit is HEAD's sha" "$( [ "$(f .commit)" = "$(head_of "$A")" ] && echo 1 || echo 0 )"
check "pinned_ref is null" "$( [ "$(f .pinned_ref)" = "null" ] && echo 1 || echo 0 )"
check "update_available true (behind origin/main)" "$( [ "$(f .update_available)" = "true" ] && echo 1 || echo 0 )"
run 0 "folder update -> 0" folder update "$A" --output-format json
run 0 "folder status, up to date" folder status "$A" --output-format json
check "update_available false" "$( [ "$(f .update_available)" = "false" ] && echo 1 || echo 0 )"
check "commit is C4" "$( [ "$(f .commit)" = "$C4" ] && echo 1 || echo 0 )"

echo "=== 34: not a work tree -> commit null, pinned_ref null ==="
mkdir -p "$WORK/plain"
run 6 "folder status on a plain folder -> 6" folder status "$WORK/plain" --output-format json
check "commit null" "$( [ "$(f .commit)" = "null" ] && echo 1 || echo 0 )"
check "pinned_ref null" "$( [ "$(f .pinned_ref)" = "null" ] && echo 1 || echo 0 )"
check "both keys present, not merely absent" "$( printf '%s' "$LAST_OUT" | jq -e 'has("commit") and has("pinned_ref")' >/dev/null && echo 1 || echo 0 )"

echo "=== 36/37: pinned to a sha ==="
run 0 "repo update --ref C2" repo update sp1 --ref "$C2" --output-format json
run 0 "status at the pin" folder status "$A" --output-format json
check "pinned_ref is the sha as given" "$( [ "$(f .pinned_ref)" = "$C2" ] && echo 1 || echo 0 )"
check "update_available false -- origin/main is C4 but the pin holds" "$( [ "$(f .update_available)" = "false" ] && echo 1 || echo 0 )"
git -C "$A" reset -q --hard "$C3"                  # moved by hand
run 0 "status off the pin" folder status "$A" --output-format json
check "commit is C3" "$( [ "$(f .commit)" = "$C3" ] && echo 1 || echo 0 )"
check "update_available true -- an update would bring it back" "$( [ "$(f .update_available)" = "true" ] && echo 1 || echo 0 )"

echo "=== 38/40: pinned to an annotated tag, unchanged upstream ==="
run 0 "repo update --ref v2" repo update sp1 --ref v2 --output-format json
SUM="$(refs_sum "$A")"
run 0 "status at the tag" folder status "$A" --output-format json
check "pinned_ref v2" "$( [ "$(f .pinned_ref)" = "v2" ] && echo 1 || echo 0 )"
check "update_available false" "$( [ "$(f .update_available)" = "false" ] && echo 1 || echo 0 )"
check "the PEELED commit was compared, not the tag object" \
    "$( [ "$(git -C "$A" rev-parse refs/tags/v2)" != "$C2" ] && [ "$(f .commit)" = "$C2" ] && echo 1 || echo 0 )"
check ".git refs byte-identical -- no fetch happened" "$( [ "$(refs_sum "$A")" = "$SUM" ] && echo 1 || echo 0 )"

echo "=== 39: the tag is force-moved upstream -> true, still without a fetch ==="
( cd "$PUB" && git tag -f -a v2 -m moved "$C3" >/dev/null && git push -q -f origin refs/tags/v2 )
SUM="$(refs_sum "$A")"
run 0 "status after the move" folder status "$A" --output-format json
check "update_available true -- the remote was asked" "$( [ "$(f .update_available)" = "true" ] && echo 1 || echo 0 )"
check "local v2 still points at C2: nothing was fetched" "$( [ "$(git -C "$A" rev-parse 'v2^{commit}')" = "$C2" ] && echo 1 || echo 0 )"
check ".git refs byte-identical" "$( [ "$(refs_sum "$A")" = "$SUM" ] && echo 1 || echo 0 )"
run 0 "folder update follows the moved tag" folder update "$A" --output-format json
check "HEAD now C3" "$( [ "$(head_of "$A")" = "$C3" ] && echo 1 || echo 0 )"
run 0 "and status agrees: false again" folder status "$A" --output-format json
check "false" "$( [ "$(f .update_available)" = "false" ] && echo 1 || echo 0 )"

echo "=== a lightweight tag has only the plain ls-remote line ==="
# HEAD is already at C3, so this is 22 -- and 22 still records the pin
run 22 "repo update --ref lw3 (already there)" repo update sp1 --ref lw3 --output-format json
check "pin recorded on 22" "$( [ "$(jq -r .repositories.sp1.pinned_ref "$(store)")" = "lw3" ] && echo 1 || echo 0 )"
run 0 "status" folder status "$A" --output-format json
check "false, resolved from the plain line" "$( [ "$(f .update_available)" = "false" ] && echo 1 || echo 0 )"

echo "=== 41: the pinned tag is deleted upstream -> Failed 10, null -- never false ==="
( cd "$PUB" && git push -q origin :refs/tags/lw3 )
run 10 "status with the pin gone upstream -> 10" folder status "$A" --output-format json
check "update_available null" "$( [ "$(f .update_available)" = "null" ] && echo 1 || echo 0 )"
check "status Failed 10" "$( [ "$(f .status.code)" = "10" ] && [ "$(f .status.status)" = "Failed" ] && echo 1 || echo 0 )"
check "description names the pin" "$( f .status.description | grep -q "lw3" && echo 1 || echo 0 )"
check "commit and pinned_ref still reported" "$( [ "$(f .commit)" = "$C3" ] && [ "$(f .pinned_ref)" = "lw3" ] && echo 1 || echo 0 )"

echo "=== 42: a pinned sha absent from .git -> Failed 10, null ==="
store_patch '.repositories.sp1.pinned_ref = "0123456789abcdef0123456789abcdef01234567"'
run 10 "status -> 10" folder status "$A" --output-format json
check "null" "$( [ "$(f .update_available)" = "null" ] && echo 1 || echo 0 )"
check "description names the pin" "$( f .status.description | grep -q 0123456 && echo 1 || echo 0 )"

echo "=== an invalid stored pin is reported, and never reaches git ==="
store_patch '.repositories.sp1.pinned_ref = "-rf"'
run 10 "status with pinned_ref -rf -> 10" folder status "$A" --output-format json
check "description points at validate --fix" "$( f .status.description | grep -q 'validate --fix' && echo 1 || echo 0 )"
check "pinned_ref shown as stored" "$( [ "$(f .pinned_ref)" = "-rf" ] && echo 1 || echo 0 )"

echo "=== 43: a tag named like a short sha is a tag ==="
# repo update runs the record's checks first, so the invalid pin above has
# to be repaired before --latest can clear anything
run 90 "repo update --latest refuses on the invalid record -> 90" repo update sp1 --latest --output-format json
check "it was 90 from the fields check" "$( [ "$(f .status.code)" = "90" ] && echo 1 || echo 0 )"
run 0 "repo validate --fix drops the bad pin" repo validate sp1 --fix --output-format json
run 0 "clear the pin" repo update sp1 --latest --output-format json
tag_at deadbee "$C3"
check "fixture: no commit starts with deadbee" "$( git -C "$PUB" rev-parse --verify -q 'deadbee^{commit}' | grep -q "$C3" && echo 1 || echo 0 )"
run 0 "repo update --ref deadbee" repo update sp1 --ref deadbee --output-format json
check "HEAD is C3" "$( [ "$(head_of "$A")" = "$C3" ] && echo 1 || echo 0 )"
( cd "$PUB" && git tag -f -a deadbee -m moved "$C4" >/dev/null && git push -q -f origin refs/tags/deadbee )
run 0 "status after moving the hex-named tag upstream" folder status "$A" --output-format json
check "true -- it was treated as a TAG and asked of the remote; hex-sniffing would say false" \
    "$( [ "$(f .update_available)" = "true" ] && echo 1 || echo 0 )"

echo "=== 44: repo status carries the pin in the projection and per location ==="
run 0 "repo status -> 0" repo status sp1 --output-format json
check "pinned_ref in the record projection" "$( [ "$(f .pinned_ref)" = "deadbee" ] && echo 1 || echo 0 )"
check "and in the location document" "$( [ "$(f '.locations[0].pinned_ref')" = "deadbee" ] && echo 1 || echo 0 )"
check "commit in the location document" "$( [ "$(f '.locations[0].commit')" = "$C3" ] && echo 1 || echo 0 )"
run 0 "repo update --latest" repo update sp1 --latest --output-format json
run 0 "repo status unpinned" repo status sp1 --output-format json
check "projection pinned_ref null when unpinned" "$( [ "$(f .pinned_ref)" = "null" ] && echo 1 || echo 0 )"
run 0 "repo status --all" repo status --all --output-format json
check "--all carries it too" "$( printf '%s' "$LAST_OUT" | jq -e '.[0] | has("pinned_ref") and (.locations[0] | has("commit"))' >/dev/null && echo 1 || echo 0 )"

echo "=== the branch case still tests emptiness: origin without the branch is 10, not false ==="
# a bare repo refuses to delete the branch its HEAD points at, so re-point
# HEAD first -- otherwise the deletion silently fails and this case tests
# nothing
( cd "$PUB" && git push -q origin main:keep )
git -C "$WORK/bare1.git" symbolic-ref HEAD refs/heads/keep
( cd "$PUB" && git push -q origin :main )
check "fixture: origin really has no main any more" \
    "$( git -C "$PUB" ls-remote origin refs/heads/main | grep -q . && echo 0 || echo 1 )"
run 10 "status with origin/main gone -> 10" folder status "$A" --output-format json
check "null, not false" "$( [ "$(f .update_available)" = "null" ] && echo 1 || echo 0 )"

gu_total
