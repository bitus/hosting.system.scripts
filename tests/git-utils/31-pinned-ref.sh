#!/usr/bin/env bash
# Fix 50-05 Phase 3: `pinned_ref` on the record.
#
# The invariant under test: the record claims a pin only when the checkouts
# actually hold it, and only `repo update` ever writes it. So the pin lands
# after a clean fan-out (0 or 22), never after a 3, never under --dry-run --
# and `folder update` with no flags follows it, which is what stops
# `git-utils update` in a checkout from rolling a pinned deployment forward.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-pin
git_global_setup

top()   { printf '%s' "$LAST_OUT" | jq -r '.status.status' 2>/dev/null; }
tcode() { printf '%s' "$LAST_OUT" | jq -r '.status.code' 2>/dev/null; }
tdesc() { printf '%s' "$LAST_OUT" | jq -r '.status.description' 2>/dev/null; }
loc_desc(){ printf '%s' "$LAST_OUT" | jq -r --arg p "$1" '.locations[] | select(.path == $p) | .status.description' 2>/dev/null; }
head_of() { git -C "$1" rev-parse HEAD; }
pin()     { jq -r '.repositories.pn1.pinned_ref // "<absent>"' "$(store)"; }
has_pin() { jq -e '.repositories.pn1 | has("pinned_ref")' "$(store)" >/dev/null 2>&1; }
A="$WORK/a"; B="$WORK/b"; PUB="$WORK/pub"

echo "=== fixtures ==="
make_repo 1 pn1 pnorg pnrepo
printf 'one\n' > "$WORK/seed1/f"; push_seed 1
run 0 "add pn1" repo add pnorg/pnrepo/main -n pn1
run 0 "clone A" repo clone pn1 "$A"
run 0 "clone B" repo clone pn1 "$B"
git clone -q "$WORK/bare1.git" "$PUB"
( cd "$PUB" && git config user.email t@t && git config user.name t )
publish() { echo "$1" >> "$PUB/f"; ( cd "$PUB" && git add -A && git commit -qm "$1" && git push -q origin main ); }
tag_at()  { ( cd "$PUB" && git tag -a "$1" -m "$1" "${2:-HEAD}" && git push -q origin "refs/tags/$1" ); }
publish two;   C2="$(git -C "$PUB" rev-parse HEAD)"; tag_at v2 "$C2"
publish three; C3="$(git -C "$PUB" rev-parse HEAD)"; tag_at v3 "$C3"
publish four;  C4="$(git -C "$PUB" rev-parse HEAD)"
check "fixture: no pin to begin with" "$( has_pin && echo 0 || echo 1 )"

echo "=== 25: --ref X across two locations writes the pin ==="
run 0 "repo update --ref v2 -> 0" repo update pn1 --ref v2 --output-format json
check "A at C2" "$( [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"
check "B at C2" "$( [ "$(head_of "$B")" = "$C2" ] && echo 1 || echo 0 )"
check "pinned_ref = v2" "$( [ "$(pin)" = "v2" ] && echo 1 || echo 0 )"
check "each location's description names the ref" "$( loc_desc "$A" | grep -q 'Reset to v2' && echo 1 || echo 0 )"

echo "=== 31: the pin is stored AS GIVEN, not the sha it resolved to ==="
check "v2, not $C2" "$( [ "$(pin)" = "v2" ] && [ "$(pin)" != "$C2" ] && echo 1 || echo 0 )"
run 0 "repo info shows it" repo info pn1 --output-format json
check "pinned_ref in the record" "$( printf '%s' "$LAST_OUT" | jq -e '.pinned_ref == "v2"' >/dev/null && echo 1 || echo 0 )"

echo "=== a repeated identical pin does not churn the store ==="
SUM="$(md5sum < "$(store)")"
run 22 "repo update --ref v2 again -> 22" repo update pn1 --ref v2 --output-format json
check "store byte-identical (date_updated not bumped)" "$( [ "$(md5sum < "$(store)")" = "$SUM" ] && echo 1 || echo 0 )"

echo "=== 30: pinned record, plain run, remote has moved on -> 22, the pin holds ==="
run 22 "repo update (plain) -> 22" repo update pn1 --output-format json
check "top Skipped" "$( [ "$(top)" = "Skipped" ] && echo 1 || echo 0 )"
check "A still at C2 although origin/main is C4" "$( [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"
check "description says it is at the PINNED ref" "$( loc_desc "$A" | grep -q 'Already at pinned v2' && echo 1 || echo 0 )"

echo "=== 19: folder update with no flags follows the record's pin ==="
run 22 "folder update A (plain) -> 22 at the pin" folder update "$A" --output-format json
check "HEAD unchanged" "$( [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"
check "description: Already at pinned v2" "$( tdesc | grep -q 'Already at pinned v2' && echo 1 || echo 0 )"
run 22 "the update alias too" update "$A" --output-format json
git -C "$A" reset -q --hard "$C4"          # someone moved the checkout by hand
run 0 "folder update A brings it BACK to the pin -> 0" folder update "$A" --output-format json
check "HEAD is C2 again" "$( [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"
check "description: Reset to pinned v2" "$( tdesc | grep -q "Reset to pinned v2 (${C2:0:7})" && echo 1 || echo 0 )"

echo "=== 20/21: folder update --latest is a one-off; the pin is untouched ==="
run 0 "folder update A --latest -> 0, to C4" folder update "$A" --latest --output-format json
check "A at C4" "$( [ "$(head_of "$A")" = "$C4" ] && echo 1 || echo 0 )"
check "record still pinned to v2" "$( [ "$(pin)" = "v2" ] && echo 1 || echo 0 )"
run 0 "then a plain folder update -> back at the pin" folder update "$A" --output-format json
check "A at C2" "$( [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"
run 0 "folder update A --ref v3 -> 0 (one-off)" folder update "$A" --ref v3 --output-format json
check "A at C3" "$( [ "$(head_of "$A")" = "$C3" ] && echo 1 || echo 0 )"
check "record STILL pinned to v2 -- folder never writes" "$( [ "$(pin)" = "v2" ] && echo 1 || echo 0 )"

echo "=== 28: --latest on a pinned record clears it and follows origin ==="
run 0 "repo update --latest -> 0" repo update pn1 --latest --output-format json
check "pinned_ref removed (absent, not null)" "$( has_pin && echo 0 || echo 1 )"
check "A at C4" "$( [ "$(head_of "$A")" = "$C4" ] && echo 1 || echo 0 )"
check "B at C4" "$( [ "$(head_of "$B")" = "$C4" ] && echo 1 || echo 0 )"
check "the record is still valid JSON with no null field" \
    "$( jq -e '.repositories.pn1 | has("pinned_ref") | not' "$(store)" >/dev/null && echo 1 || echo 0 )"

echo "=== 29: --latest on an unpinned record: exit as today, no field created ==="
SUM="$(md5sum < "$(store)")"
run 22 "repo update --latest, up to date -> 22" repo update pn1 --latest --output-format json
check "store byte-identical" "$( [ "$(md5sum < "$(store)")" = "$SUM" ] && echo 1 || echo 0 )"
check "no pinned_ref appeared" "$( has_pin && echo 0 || echo 1 )"

echo "=== 27: --ref under --dry-run is never written ==="
run 0 "repo update --ref v2 --dry-run -> 0" repo update pn1 --ref v2 --dry-run --output-format json
check "no pin written" "$( has_pin && echo 0 || echo 1 )"
check "A untouched" "$( [ "$(head_of "$A")" = "$C4" ] && echo 1 || echo 0 )"

echo "=== 26: --ref with one failing location -> 3, pin NOT written ==="
rm -rf "$B/.git"                                   # B is no longer a work tree
run 3 "repo update --ref v2 with B broken -> 3" repo update pn1 --ref v2 --output-format json
check "top code 3" "$( [ "$(tcode)" = "3" ] && echo 1 || echo 0 )"
check "pinned_ref absent -- not null, not empty" "$( has_pin && echo 0 || echo 1 )"
check "A WAS reset (every location is still processed)" "$( [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"
run 3 "an unresolvable --ref is a failed location -> 3" repo update pn1 --ref nope --output-format json
check "still no pin" "$( has_pin && echo 0 || echo 1 )"
rm -rf "$B"; store_patch '.repositories.pn1.locations |= map(select(.path != "'"$B"'"))'
run 0 "repo update --ref v3 with B pruned -> 0" repo update pn1 --ref v3 --output-format json
check "pin written now: v3" "$( [ "$(pin)" = "v3" ] && echo 1 || echo 0 )"

echo "=== a pinned record whose pin no longer resolves ==="
( cd "$PUB" && git push -q origin :refs/tags/v3 )
run 3 "repo update (plain) with the pinned tag deleted upstream -> 3" repo update pn1 --output-format json
check "location reports 5" "$( printf '%s' "$LAST_OUT" | jq -e --arg p "$A" '.locations[] | select(.path == $p) | .status.code == 5' >/dev/null && echo 1 || echo 0 )"
check "description says the PINNED ref does not resolve" "$( loc_desc "$A" | grep -q "pinned ref 'v3' does not resolve" && echo 1 || echo 0 )"
check "pin left in place -- a failed run never rewrites it" "$( [ "$(pin)" = "v3" ] && echo 1 || echo 0 )"
run 0 "repo update --latest recovers -> 0" repo update pn1 --latest --output-format json
check "unpinned" "$( has_pin && echo 0 || echo 1 )"

echo "=== flag rules are shared with folder update ==="
run 2 "--ref with --latest -> 2" repo update pn1 --ref v2 --latest
run 2 "--ref -rf -> 2" repo update pn1 --ref -rf
run 2 "--ref with no value -> 2" repo update pn1 --ref
check "help documents the three modes" "$( bash "$GU" repo update -h | grep -q 'pinned_ref' && echo 1 || echo 0 )"

echo "=== 45: repo validate rejects a malformed pin ==="
for bad in '""' '"-rf"' '"a b"' '3' 'null'; do
    store_patch ".repositories.pn1.pinned_ref = $bad"
    run 1 "validate with pinned_ref = $bad -> 1" repo validate pn1 --output-format json
    check "fields Failed 90, names pinned_ref ($bad)" \
        "$( printf '%s' "$LAST_OUT" | jq -e '.checks.fields.code == 90 and (.checks.fields.description | test("pinned_ref"))' >/dev/null && echo 1 || echo 0 )"
done
echo "=== a malformed stored pin never reaches git ==="
store_patch '.repositories.pn1.pinned_ref = "-rf"'
run 90 "folder update A with pinned_ref -rf -> 90" folder update "$A" --output-format json
check "description points at validate --fix" "$( tdesc | grep -q 'validate --fix' && echo 1 || echo 0 )"
check "A untouched" "$( [ "$(head_of "$A")" = "$C4" ] && echo 1 || echo 0 )"

echo "=== 46: repo validate --fix removes it ==="
run 0 "validate --fix -> 0" repo validate pn1 --fix --output-format json
check "fields Fixed, naming pinned_ref" \
    "$( printf '%s' "$LAST_OUT" | jq -e '.checks.fields.status == "Fixed" and (.checks.fields.description | test("pinned_ref"))' >/dev/null && echo 1 || echo 0 )"
check "field gone" "$( has_pin && echo 0 || echo 1 )"
run 0 "validate again -> 0, nothing to fix" repo validate pn1 --output-format json
check "fields Ok" "$( printf '%s' "$LAST_OUT" | jq -e '.checks.fields.status == "Ok"' >/dev/null && echo 1 || echo 0 )"

echo "=== 47: a valid pin validates clean; an unpinned 1.1 store needs nothing ==="
run 0 "repo update --ref v2 -> 0" repo update pn1 --ref v2 --output-format json
run 0 "validate a pinned record -> 0" repo validate pn1 --output-format json
check "fields Ok with a valid pin" "$( printf '%s' "$LAST_OUT" | jq -e '.checks.fields.status == "Ok"' >/dev/null && echo 1 || echo 0 )"
run 0 "whole-store validate -> 0" validate --output-format json
run 0 "repo update --latest" repo update pn1 --latest --output-format json
run 0 "whole-store validate, unpinned -> 0, no conversion" validate --output-format json
check "database Ok, not Fixed" "$( printf '%s' "$LAST_OUT" | jq -e '.database.status == "Ok"' >/dev/null && echo 1 || echo 0 )"

echo "=== 32: the pin write is best-effort under the store lock ==="
LOCK="$(store).lock"
( exec 9>"$LOCK"; flock 9; sleep 60 ) &
HOLDER=$!
sleep 0.5
# A is at C4 and unpinned, so --ref v2 resets it: the git work succeeds (0)
# and both store writes -- images, then the pin -- wait out LOCK_WAIT and warn.
run 0 "repo update --ref v2 while the lock is held -> git work done, exit 0" repo update pn1 --ref v2 --output-format json
check "A was reset regardless" "$( [ "$(head_of "$A")" = "$C2" ] && echo 1 || echo 0 )"
check "warned about the lock" "$( printf '%s' "$LAST_ERR" | grep -qi 'lock' && echo 1 || echo 0 )"
check "pin not written" "$( has_pin && echo 0 || echo 1 )"
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null

gu_total
