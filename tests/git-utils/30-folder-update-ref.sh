#!/usr/bin/env bash
# Fix 50-05 Phase 2: `folder update --ref` / `--latest`, and the fetch flags.
#
# Two things are load-bearing here and neither is the flag parsing. The fetch
# now carries --force, because git REFUSES a force-moved tag without it
# ("would clobber existing tag", exit 1) -- so before this phase one re-tagged
# release upstream would have failed every later update, pinned or not. And a
# --ref target is decided by sha equality, not by `rev-list --count`, because
# a rollback to an older commit is exactly the case where the count is 0.
#
# The plain run keeps 50-04's contract: a checkout that is merely AHEAD of its
# remote is still 22 -- the pin (phase 3) is what will give a plain run a
# reason to reset backwards.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-fupref
git_global_setup

st()      { printf '%s' "$LAST_OUT" | jq -r '.status.status' 2>/dev/null; }
desc()    { printf '%s' "$LAST_OUT" | jq -r '.status.description' 2>/dev/null; }
head_of() { git -C "$1" rev-parse HEAD; }
CO="$WORK/co"
OTHER="$WORK/other"

echo "=== fixtures ==="
make_repo 1 fr1 frorg frrepo
echo one > "$WORK/seed1/f"; push_seed 1
run 0 "add fr1" repo add frorg/frrepo/main -n fr1
run 0 "clone fr1" repo clone fr1 "$CO"
git clone -q "$WORK/bare1.git" "$OTHER"
( cd "$OTHER" && git config user.email t@t && git config user.name t )

publish() {   # publish <text> -- one more commit on the remote's main
    echo "$1" >> "$OTHER/f"
    ( cd "$OTHER" && git add -A && git commit -qm "$1" && git push -q origin main )
}
tag_at() {    # tag_at <name> [<rev>] [-l] -- annotated unless -l, pushed
    local name="$1" rev="${2:-HEAD}"
    if [ "${3:-}" = "-l" ]; then ( cd "$OTHER" && git tag "$name" "$rev" )
    else ( cd "$OTHER" && git tag -a "$name" -m "$name" "$rev" ); fi
    ( cd "$OTHER" && git push -q origin "refs/tags/$name" )
}
remote_sha() { git -C "$OTHER" rev-parse "$1"; }

publish two;   C2="$(remote_sha HEAD)"; tag_at v2 "$C2"
publish three; C3="$(remote_sha HEAD)"; tag_at v3 "$C3"
publish four;  C4="$(remote_sha HEAD)"; tag_at lw4 "$C4" -l
STORE_BEFORE="$(md5sum < "$(store)")"

echo "=== 12: --ref <sha> on the branch, checkout behind ==="
run 0 "--ref C2 -> 0" folder update --output-format json "$CO" --ref "$C2"
check "HEAD is C2, not the branch head" "$( [ "$(head_of "$CO")" = "$C2" ] && echo 1 || echo 0 )"
check "description names the ref and short sha" "$( desc | grep -q "Reset to $C2 (${C2:0:7})" && echo 1 || echo 0 )"
check "status Ok" "$( [ "$(st)" = "Ok" ] && echo 1 || echo 0 )"

echo "=== 13: --ref <annotated tag> ==="
run 0 "--ref v3 -> 0" folder update --output-format json "$CO" --ref v3
check "HEAD is the tag's COMMIT, not the tag object" "$( [ "$(head_of "$CO")" = "$C3" ] && echo 1 || echo 0 )"
check "the tag exists locally after the fetch" "$( git -C "$CO" rev-parse --verify -q refs/tags/v3 >/dev/null && echo 1 || echo 0 )"
run 0 "--ref lightweight tag -> 0" folder update --output-format json "$CO" --ref lw4
check "HEAD is C4" "$( [ "$(head_of "$CO")" = "$C4" ] && echo 1 || echo 0 )"

echo "=== 14: --ref to an OLDER commit is a rollback, not 'nothing to do' ==="
run 0 "--ref v2 from C4 -> 0" folder update --output-format json "$CO" --ref v2
check "HEAD moved backwards to C2" "$( [ "$(head_of "$CO")" = "$C2" ] && echo 1 || echo 0 )"
check "working tree matches: 'four' is gone" "$( grep -q four "$CO/f" && echo 0 || echo 1 )"
check "rev-list would have said 0 -- the count is not the decision" \
    "$( [ "$(git -C "$CO" rev-list --count "$C4..$C2")" = "0" ] && echo 1 || echo 0 )"

echo "=== 15: --ref already at HEAD -> 22, description names the ref ==="
run 22 "--ref v2 at C2 -> 22" folder update --output-format json "$CO" --ref v2
check "status Skipped" "$( [ "$(st)" = "Skipped" ] && echo 1 || echo 0 )"
check "description says 'Already at v2'" "$( desc | grep -q "Already at v2" && echo 1 || echo 0 )"
check "HEAD unchanged" "$( [ "$(head_of "$CO")" = "$C2" ] && echo 1 || echo 0 )"
run 22 "--ref <same sha> -> 22" folder update --output-format json "$CO" --ref "$C2"

echo "=== 16: unresolvable ref -> 5, tree untouched ==="
BEFORE="$(head_of "$CO")"
run 5 "--ref nope -> 5" folder update --output-format json "$CO" --ref nope
check "status Failed 5" "$( [ "$(st)" = "Failed" ] && [ "$(printf '%s' "$LAST_OUT" | jq -r .status.code)" = "5" ] && echo 1 || echo 0 )"
check "description names the ref" "$( desc | grep -q "'nope'" && echo 1 || echo 0 )"
check "HEAD unchanged" "$( [ "$(head_of "$CO")" = "$BEFORE" ] && echo 1 || echo 0 )"
run 5 "--ref <unknown sha> -> 5" folder update --output-format json "$CO" --ref 0123456789abcdef0123456789abcdef01234567

echo "=== 17: a commit from another branch -> 2, tree untouched ==="
( cd "$OTHER" && git checkout -q -b side "$C2" && echo side > g && git add g && git commit -qm side && git push -q origin side && git checkout -q main )
SIDE="$(remote_sha side)"
run 2 "--ref <side commit> -> 2" folder update --output-format json "$CO" --ref "$SIDE"
check "status Failed 2" "$( [ "$(printf '%s' "$LAST_OUT" | jq -r .status.code)" = "2" ] && echo 1 || echo 0 )"
check "description says not on origin/main" "$( desc | grep -q "not on origin/main" && echo 1 || echo 0 )"
check "HEAD unchanged" "$( [ "$(head_of "$CO")" = "$BEFORE" ] && echo 1 || echo 0 )"
check "the side commit WAS fetched -- refusal is by ancestry, not ignorance" \
    "$( git -C "$CO" cat-file -e "$SIDE" 2>/dev/null && echo 1 || echo 0 )"

echo "=== 18: --ref with --latest -> 2, before any fetch ==="
sleep 1
FH="$CO/.git/FETCH_HEAD"; FH_BEFORE="$(stat -c %Y "$FH")"
run 2 "--ref v2 --latest -> 2" folder update "$CO" --ref v2 --latest
check "stderr names both flags" "$( printf '%s' "$LAST_ERR" | grep -q -- '--ref and --latest' && echo 1 || echo 0 )"
check "no fetch happened" "$( [ "$(stat -c %Y "$FH")" = "$FH_BEFORE" ] && echo 1 || echo 0 )"
run 2 "--ref with no value -> 2" folder update "$CO" --ref
run 2 "--ref -rf -> 2 (never reaches git)" folder update "$CO" --ref -rf
run 2 "--ref 'a b' -> 2" folder update "$CO" --ref 'a b'
run 2 "--ref .hidden -> 2 (must start alphanumeric)" folder update "$CO" --ref .hidden
run 2 "--ref via the update alias, bad value" update "$CO" --ref 'x;y'

echo "=== 22: --ref under --dry-run: decides, does not move ==="
run 0 "--ref C4 --dry-run -> 0" folder update --output-format json "$CO" --ref "$C4" --dry-run
check "HEAD still C2" "$( [ "$(head_of "$CO")" = "$C2" ] && echo 1 || echo 0 )"
check "description says would reset" "$( desc | grep -q "Would reset to $C4" && echo 1 || echo 0 )"
run 22 "--ref C2 --dry-run at C2 -> 22" folder update --output-format json "$CO" --ref "$C2" --dry-run

echo "=== --latest alone is the plain run ==="
run 0 "--latest from C2 -> 0, to the branch head" folder update --output-format json "$CO" --latest
check "HEAD is C4" "$( [ "$(head_of "$CO")" = "$C4" ] && echo 1 || echo 0 )"
check "description counts commits, as the plain run does" "$( desc | grep -q 'Updated 2 commit' && echo 1 || echo 0 )"
run 22 "--latest when up to date -> 22" folder update --output-format json "$CO" --latest
check "description is the plain 'Already up to date'" "$( [ "$(desc)" = "Already up to date" ] && echo 1 || echo 0 )"

echo "=== the plain run keeps 50-04's contract: AHEAD is still 22 ==="
echo local >> "$CO/f"; ( cd "$CO" && git add -A && git commit -qm local )
LOCAL="$(head_of "$CO")"
run 22 "ahead-only checkout, plain run -> 22" folder update --output-format json "$CO"
check "local commit kept" "$( [ "$(head_of "$CO")" = "$LOCAL" ] && echo 1 || echo 0 )"
run 0 "--ref <branch head> from ahead -> 0: equality, not the count" folder update --output-format json "$CO" --ref "$C4"
check "back on C4, local commit discarded" "$( [ "$(head_of "$CO")" = "$C4" ] && echo 1 || echo 0 )"

echo "=== 23 (unpinned half): a force-moved tag must not break the next update ==="
# v2 currently points at C2 and the checkout has it. Move it upstream.
( cd "$OTHER" && git tag -f -a v2 -m moved "$C3" >/dev/null && git push -q -f origin refs/tags/v2 )
publish five; C5="$(remote_sha HEAD)"
run 0 "plain update after a tag moved upstream -> 0 (would be 10 without --force)" folder update --output-format json "$CO"
check "HEAD at the new branch head" "$( [ "$(head_of "$CO")" = "$C5" ] && echo 1 || echo 0 )"
check "the moved tag arrived: v2 is now C3 locally" \
    "$( [ "$(git -C "$CO" rev-parse 'v2^{commit}')" = "$C3" ] && echo 1 || echo 0 )"
run 0 "--ref v2 now lands on C3" folder update --output-format json "$CO" --ref v2
check "HEAD is C3" "$( [ "$(head_of "$CO")" = "$C3" ] && echo 1 || echo 0 )"

echo "=== a tag deleted upstream is pruned, so --ref reports it gone ==="
( cd "$OTHER" && git push -q origin :refs/tags/v3 )
run 0 "plain update (prunes) -> 0" folder update --output-format json "$CO"
check "v3 no longer resolves locally" "$( git -C "$CO" rev-parse --verify -q 'v3^{commit}' >/dev/null && echo 0 || echo 1 )"
run 5 "--ref v3 -> 5" folder update --output-format json "$CO" --ref v3

echo "=== the documented cost: a LOCAL-only tag is pruned too ==="
git -C "$CO" tag localonly
check "fixture: local tag exists" "$( git -C "$CO" rev-parse --verify -q refs/tags/localonly >/dev/null && echo 1 || echo 0 )"
run 22 "plain update -> 22" folder update --output-format json "$CO"
check "local-only tag is gone" "$( git -C "$CO" rev-parse --verify -q refs/tags/localonly >/dev/null && echo 0 || echo 1 )"
check "the help text says so" "$( bash "$GU" folder update -h | grep -q 'exist only locally' && echo 1 || echo 0 )"

echo "=== 24: no folder update form writes the store ==="
check "store byte-identical after every form above" "$( [ "$(md5sum < "$(store)")" = "$STORE_BEFORE" ] && echo 1 || echo 0 )"
check "and no pinned_ref appeared" "$( jq -e '.repositories.fr1 | has("pinned_ref") | not' "$(store)" >/dev/null && echo 1 || echo 0 )"

echo "=== validation failures still win over the flags ==="
run 5 "--ref on a missing folder -> 5 from folder validate" folder update "$WORK/nope" --ref v2

gu_total
