#!/usr/bin/env bash
# Fix: "Permission denied" after updating the repo on a production host.
#
# `git reset --hard` restores a file with the mode git recorded for it. The
# scripts were committed 100644, so an update stripped the executable bit that
# `setup` had applied, and every later run through the /usr/local/sbin symlink
# failed. Two halves to the fix: the bit is recorded in git, and re-running
# `setup` repairs it without having to delete the symlink first.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-execbit
git_global_setup
# ../.. because these suites live in tests/git-utils/, not tests/. This was
# ".." and silently wrong after the suites were reorganised: `git ls-files -s
# git-utils` run from tests/ matches the tests/git-utils DIRECTORY and returns
# a mode per suite file, so every assertion below compared 100644 against
# 100755. It went unnoticed because this suite needs sudo and had not run since.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

echo "=== the shipped repo records the executable bit ==="
# These four read the INDEX of the repo the suites were copied from, so they
# only mean anything where that repo exists. On the lab VM the scripts arrive
# by scp with no .git at all, and a missing repository must not read as a
# failing mode -- nor, worse, as a passing one.
if git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    for f in git-utils setup system-setup; do
        mode="$(git -C "$REPO_ROOT" ls-files -s "$f" | awk '{print $1}')"
        check "$f is 100755 in git" "$( [ "$mode" = "100755" ] && echo 1 || echo 0 )"
    done
    mode="$(git -C "$REPO_ROOT" ls-files -s command-shortcuts | awk '{print $1}')"
    check "command-shortcuts stays 100644 (sourced, no shebang)" \
        "$( [ "$mode" = "100644" ] && echo 1 || echo 0 )"
else
    for f in git-utils setup system-setup command-shortcuts; do
        skip "$f mode recorded in git" "no repository at $REPO_ROOT"
    done
fi

echo "=== a recorded 100755 survives fetch/reset/clean ==="
# stand up a tiny repo the way the production host has one
git init -q --bare "$WORK/origin.git"
mkdir -p "$WORK/checkout"
( cd "$WORK/checkout" && git init -q \
    && printf '#!/usr/bin/env bash\necho ran\n' > tool \
    && git add tool && git update-index --chmod=+x tool \
    && git commit -qm one && git remote add origin "$WORK/origin.git" \
    && git push -q origin main )
check "committed as 100755" \
    "$( [ "$(cd "$WORK/checkout" && git ls-files -s tool | awk '{print $1}')" = "100755" ] && echo 1 || echo 0 )"
chmod -x "$WORK/checkout/tool"
( cd "$WORK/checkout" && git fetch -q origin && git reset -q --hard origin/main && git clean -qfd )
check "reset --hard restored the executable bit" "$( [ -x "$WORK/checkout/tool" ] && echo 1 || echo 0 )"

echo "--- and a 100644 file does NOT survive it (the original bug) ---"
( cd "$WORK/checkout" && printf '#!/usr/bin/env bash\necho ran\n' > plain \
    && git add plain && git update-index --chmod=-x plain \
    && git commit -qm two && git push -q origin main )
chmod +x "$WORK/checkout/plain"
( cd "$WORK/checkout" && git fetch -q origin && git reset -q --hard origin/main && git clean -qfd )
check "a 100644 file loses the bit on reset --hard" \
    "$( [ -x "$WORK/checkout/plain" ] && echo 0 || echo 1 )"

echo "=== setup repairs a stripped bit without deleting the symlink ==="
SBIN=/usr/local/sbin
# The guard is NOT `-w $SBIN`. `setup` writes there through $SUDO, so what
# decides whether this block can run is 'can we get root', not 'can this
# user write'. The old test skipped on every host with passwordless sudo --
# which is exactly the host worth running it on.
if [ -w "$SBIN" ]; then
    SUDO_T=""
elif sudo -n true 2>/dev/null; then
    SUDO_T="sudo"
else
    SUDO_T="-"
fi
if [ "$SUDO_T" = "-" ]; then
    skip "setup repairs a stripped bit in place" "$SBIN needs root and sudo needs a password"
else
    $SUDO_T rm -f "$SBIN/git-utils"
    run 0 "first setup installs the symlink -> 0" setup
    check "symlink created" "$( [ -L "$SBIN/git-utils" ] && echo 1 || echo 0 )"
    check "target is executable" "$( [ -x "$GU" ] && echo 1 || echo 0 )"
    check "runs through the symlink" \
        "$( "$SBIN/git-utils" -h >/dev/null 2>&1 && echo 1 || echo 0 )"

    # exactly what an update does to the checkout
    chmod -x "$GU"
    check "running through the symlink now fails" \
        "$( "$SBIN/git-utils" -h >/dev/null 2>&1 && echo 0 || echo 1 )"

    run 0 "re-running setup -> 0" setup
    check "setup said it restored the bit" \
        "$( echo "$LAST_OUT" | grep -q 'restored the executable bit' && echo 1 || echo 0 )"
    check "symlink was left alone" "$( [ -L "$SBIN/git-utils" ] && echo 1 || echo 0 )"
    check "target executable again" "$( [ -x "$GU" ] && echo 1 || echo 0 )"
    check "runs through the symlink again" \
        "$( "$SBIN/git-utils" -h >/dev/null 2>&1 && echo 1 || echo 0 )"

    echo "--- a setup with nothing to repair is quiet about it ---"
    run 0 "third setup -> 0" setup
    check "no spurious 'restored' message" \
        "$( echo "$LAST_OUT" | grep -q 'restored the executable bit' && echo 0 || echo 1 )"
    check "warns that the symlink already points here" \
        "$( echo "$LAST_ERR" | grep -q 'already points here' && echo 1 || echo 0 )"

    # Fix 50-06 split this case in two. It used to plant a symlink to
    # /nonexistent/... and assert that it was reported and kept -- but a
    # symlink whose target is GONE is exactly what a moved checkout leaves
    # behind, and keeping it is why re-running setup could not repair one.
    # What must still be left alone is a symlink to a script that EXISTS.
    echo "--- 54: a symlink to another LIVE script is reported and left alone ---"
    mkdir -p "$WORK/elsewhere"
    printf '#!/bin/sh\n' > "$WORK/elsewhere/git-utils"; chmod +x "$WORK/elsewhere/git-utils"
    $SUDO_T rm -f "$SBIN/git-utils"
    $SUDO_T ln -s "$WORK/elsewhere/git-utils" "$SBIN/git-utils"
    run 0 "54: setup with a live foreign symlink -> 0" setup
    check "54: names the path it actually points at" \
        "$( echo "$LAST_ERR" | grep -q "points at '$WORK/elsewhere/git-utils'" && echo 1 || echo 0 )"
    check "54: the symlink was not touched" \
        "$( [ "$(readlink "$SBIN/git-utils")" = "$WORK/elsewhere/git-utils" ] && echo 1 || echo 0 )"

    echo "--- 53: a symlink whose target is gone is repointed ---"
    $SUDO_T rm -f "$SBIN/git-utils"
    $SUDO_T ln -s /nonexistent/elsewhere/git-utils "$SBIN/git-utils"
    run 0 "53: setup with a dangling symlink -> 0" setup
    check "53: repointed at the script that ran" \
        "$( [ "$(readlink "$SBIN/git-utils")" = "$(realpath "$GU")" ] && echo 1 || echo 0 )"
    check "53: said so, naming the target that is gone" \
        "$( echo "$LAST_OUT" | grep 'no longer exists' | grep -q '/nonexistent/elsewhere/git-utils' && echo 1 || echo 0 )"
    check "53: did not ALSO warn that it points elsewhere" \
        "$( echo "$LAST_ERR" | grep -q 'points at' && echo 0 || echo 1 )"
    check "53: runs through the symlink" \
        "$( "$SBIN/git-utils" -h >/dev/null 2>&1 && echo 1 || echo 0 )"
    run 0 "55: the next run -> 0" setup
    check "55: now it already points here, and is left" \
        "$( echo "$LAST_ERR" | grep -q 'already points here' && echo 1 || echo 0 )"

    echo "--- 136: a target this user cannot REACH is not a target that is gone ---"
    # `[ -e link ]` is false here too, which is the whole trap: decided as an
    # ordinary user this live symlink would look dead and be taken over.
    # Needs a real sudo to build -- as root nothing is unreachable.
    if [ "$SUDO_T" = "sudo" ]; then
        sudo mkdir -p "$WORK/locked"
        sudo cp "$WORK/elsewhere/git-utils" "$WORK/locked/git-utils"
        sudo chmod 700 "$WORK/locked"
        sudo ln -sfn "$WORK/locked/git-utils" "$SBIN/git-utils"
        check "136: the fixture is real -- the target is invisible to this user" \
            "$( [ -e "$SBIN/git-utils" ] && echo 0 || echo 1 )"
        run 0 "136: setup -> 0" setup
        check "136: the symlink was not touched" \
            "$( [ "$(readlink "$SBIN/git-utils")" = "$WORK/locked/git-utils" ] && echo 1 || echo 0 )"
        check "136: reported as pointing elsewhere, not as repaired" \
            "$( echo "$LAST_ERR" | grep -q 'points at' && ! echo "$LAST_OUT" | grep -q 'no longer exists' && echo 1 || echo 0 )"
        sudo rm -rf "$WORK/locked"
    else
        skip "136: an unreachable target is not treated as dangling" "needs sudo to build a root-only directory"
    fi
    $SUDO_T rm -f "$SBIN/git-utils"
fi

gu_total
