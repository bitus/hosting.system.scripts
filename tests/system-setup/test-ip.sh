#!/usr/bin/env bash
# End-to-end tests for `system-setup ip` and /etc/hosts (fix 2026-12-07,
# phase 5, E1-E10).
#
# The only suite that runs the real `ip` against this host's real network
# files. The lab VM is reached over the network alone - no console, no
# snapshot revert - so restarting its networking with a wrong configuration
# loses it. The safety rules therefore come before the cases:
#
#   * Every `ip` run passes --no-restart and every document says
#     `restart: false`. The wrappers below refuse anything else and abort the
#     suite. --no-restart returns before ip_stop_dhcp_client and the restart,
#     so the live interface is never touched.
#   * The host's values are read from its own ens192 block and hostname,
#     never hardcoded, so the network part matches by construction and most
#     runs never enter the full path at all.
#   * Every file `ip` can write, and the static hostname, is snapshotted and
#     restored by trap on any exit; the last assertions compare md5s.
#   * networking.service's InvocationID and ens192's live address are checked
#     after every case. The ID changes if the service was restarted - whatever
#     the script's own output says.
#
#   bash tests/test-ip.sh

# check() takes code to eval later, so its expressions are single-quoted on
# purpose (SC2016), and names used only inside them - has, hasx, IP_LINE, the
# md5 baselines - are invisible to shellcheck as uses (SC2034, SC2317).
# shellcheck disable=SC2016,SC2034,SC2317

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${SCRIPT:-$REPO/system-setup}"

PASS=0; FAIL=0
declare -a FAILURES=()
ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); FAILURES+=("$1"); }
check() { if eval "$2"; then ok; else bad "$1: $3"; fi; }

finish() {
    echo
    echo "passed: $PASS   failed: $FAIL"
    if [ "$FAIL" -ne 0 ]; then
        printf '\n'
        for f in "${FAILURES[@]}"; do printf '  FAIL %s\n' "$f"; done
        exit 1
    fi
    exit 0
}
skip() { echo "  ($1, skipping)"; finish; }

# --- preconditions -------------------------------------------------------------

[ -d /sys/class/net/ens192 ] || skip "no ens192 on this host"
BLOCK="$(sed -n '/^# >>> system-setup ens192 >>>$/,/^# <<< system-setup ens192 <<<$/p' /etc/network/interfaces 2>/dev/null)"
[ -n "$BLOCK" ] || skip "no system-setup ens192 block in /etc/network/interfaces"
if pgrep -x dhcpcd >/dev/null || pgrep -x dhclient >/dev/null; then
    skip "a DHCP client is running and could rewrite resolv.conf behind the tests"
fi

ADDR_CIDR="$(awk '$1 == "address" { print $2 }' <<< "$BLOCK")"
GW="$(awk '$1 == "gateway" { print $2 }' <<< "$BLOCK")"
mapfile -t DNS < <(awk '$1 == "dns-nameservers" { for (i = 2; i <= NF; i++) print $i }' <<< "$BLOCK")
FQDN="$(hostnamectl --static)"
ADDR="${ADDR_CIDR%%/*}"
SHORT="${FQDN%%.*}"
if [ -z "$ADDR_CIDR" ] || [ -z "$GW" ] || [ "${#DNS[@]}" -lt 2 ] || [ "$FQDN" = "$SHORT" ]; then
    skip "could not derive address, gateway, two DNS servers and an FQDN from this host (E7 needs two DNS servers to swap)"
fi

# The host's own values, and the same with the DNS order reversed. Swapping
# two working servers is the only network change any case makes: if it were
# ever applied, name resolution would still work and the gateway is the same.
ARGS=("$ADDR_CIDR" -n "$FQDN" -g "$GW")
SWAP=("$ADDR_CIDR" -n "$FQDN" -g "$GW")
for d in "${DNS[@]}"; do ARGS+=(-d "$d"); done
for (( i = ${#DNS[@]} - 1; i >= 0; i-- )); do SWAP+=(-d "${DNS[$i]}"); done

# An address on the same network that is not this host's, for the stale line.
STALE="${ADDR%.*}.250"; [ "$STALE" != "$ADDR" ] || STALE="${ADDR%.*}.251"

echo "### host: $FQDN at $ADDR_CIDR, gateway $GW, dns ${DNS[*]}"

# --- snapshot and restore -------------------------------------------------------

MANAGED=(/etc/network/interfaces /etc/hosts /etc/resolv.conf /etc/resolv.conf.head)
SNAP="$(mktemp -d)"
DOCS="$(mktemp -d)"
snap_of() { printf '%s/%s' "$SNAP" "$(tr / _ <<< "$1")"; }
for f in "${MANAGED[@]}"; do
    if [ -e "$f" ]; then sudo cp -p "$f" "$(snap_of "$f")"; fi
done
HOST_BEFORE="$FQDN"
BAKS_BEFORE="$(ls -1 /etc/hosts.bak /etc/resolv.conf.bak /etc/resolv.conf.head.bak /etc/network/interfaces.bak 2>/dev/null)"
INVOCATION="$(systemctl show -p InvocationID --value networking.service 2>/dev/null)"
LIVE_ADDR="$(ip -4 -o addr show dev ens192 | awk '{ print $4 }')"
# others -- every line of /etc/hosts outside our block that no case may touch:
# not a 127.0.1.1 line, which is stripped by design, and not a line naming this
# host, which cases add and remove on purpose. Whatever else the host carries -
# hand-written lines for other services, comments, the IPv6 lines - must come
# through every case byte-identical. Generic on purpose: it holds on any lab
# host, and is never vacuous because one host happens to carry no such lines.
others() {
    sudo awk -v open="# >>> system-setup >>>" -v close_marker="# <<< system-setup <<<" \
        -v fqdn="$FQDN" -v short="$SHORT" '
        BEGIN { fqdn = tolower(fqdn); short = tolower(short) }
        $0 == open         { inb = 1; next }
        $0 == close_marker { inb = 0; next }
        inb                { next }
        $1 == "127.0.1.1"  { next }
        {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^#/) break
                n = tolower($i)
                if (n == fqdn || n == short) next
            }
            print
        }
    ' /etc/hosts
}
OTHERS_BEFORE="$(others)"

restore() {
    local f s
    for f in "${MANAGED[@]}"; do
        s="$(snap_of "$f")"
        if [ -e "$s" ]; then sudo cp -p "$s" "$f"; else sudo rm -f "$f"; fi
    done
    if [ "$(hostnamectl --static)" != "$HOST_BEFORE" ]; then
        sudo hostnamectl set-hostname "$HOST_BEFORE" --static
    fi
    # pristine backups this run created - every one that exists was there before
    for f in /etc/hosts.bak /etc/resolv.conf.bak /etc/resolv.conf.head.bak /etc/network/interfaces.bak; do
        if [ -e "$f" ] && ! grep -qxF -- "$f" <<< "$BAKS_BEFORE"; then sudo rm -f "$f"; fi
    done
    return 0
}
trap 'restore; sudo rm -rf "$SNAP"; rm -rf "$DOCS"' EXIT
trap 'exit 130' INT TERM

# --- the only two ways this suite runs the script -------------------------------

# ss_ip <args...> -- the real `ip`, and only ever with --no-restart
ss_ip() {
    local a seen=0
    for a in "$@"; do if [ "$a" = "--no-restart" ]; then seen=1; fi; done
    if [ "$seen" -ne 1 ]; then
        echo "test-ip.sh: REFUSING to run ip without --no-restart: $*" >&2
        exit 99
    fi
    OUT="$(bash "$SCRIPT" ip "$@" 2>&1)"; RC=$?
}

# ss_file <doc> -- the real `file`, and only for a document that says restart: false
ss_file() {
    if ! grep -qE '^[[:space:]]+restart:[[:space:]]*false[[:space:]]*$' "$1"; then
        echo "test-ip.sh: REFUSING to run a document without restart: false: $1" >&2
        exit 99
    fi
    OUT="$(bash "$SCRIPT" file "$1" 2>&1)"; RC=$?
}

# --- what every case checks ----------------------------------------------------

has()  { grep -qF -- "$2" <<< "$1"; }
hasx() { grep -qxF -- "$2" <<< "$1"; }
md5()  { sudo md5sum "$1" 2>/dev/null | cut -d' ' -f1; }
block_line() { sed -n '/^# >>> system-setup >>>$/,/^# <<< system-setup <<<$/p' /etc/hosts | sed -n 2p; }
IP_LINE="$(printf '%s\t%s\t%s' "$ADDR" "$FQDN" "$SHORT")"
LO_LINE="$(printf '127.0.1.1\t%s\t%s' "$FQDN" "$SHORT")"
strays() {
    sudo find /etc /etc/network -maxdepth 1 -type f -perm 0600 \
        \( -name 'hosts.??????' -o -name 'interfaces.??????' -o -name 'resolv.conf.??????' \) | wc -l
}

# after <id> -- the invariants, after every case
after() {
    local id="$1"
    if [ "$(systemctl show -p InvocationID --value networking.service 2>/dev/null)" = "$INVOCATION" ]; then ok; else
        bad "$id: networking.service was RESTARTED"
    fi
    if [ "$(ip -4 -o addr show dev ens192 | awk '{ print $4 }')" = "$LIVE_ADDR" ]; then ok; else
        bad "$id: the live address of ens192 changed"
    fi
    if [ "$(others)" = "$OTHERS_BEFORE" ]; then ok; else
        bad "$id: a line outside our block that no case touches was changed"
    fi
    if sudo -n true 2>&1 | grep -q 'unable to resolve host'; then
        bad "$id: the host's own name no longer resolves"
    else ok; fi
}

# loopback_start -- the state of a host an earlier release provisioned: our
# block on 127.0.1.1. Restores, then makes sure, whatever the snapshot held.
loopback_start() {
    restore
    ss_ip "${ARGS[@]}" --hosts-loopback --no-restart
    if [ "$RC" = 0 ] && [ "$(block_line)" = "$LO_LINE" ]; then ok; else
        bad "$1 setup: could not reach a 127.0.1.1 block :: rc=$RC $(tail -2 <<< "$OUT")"
    fi
}

# --- the cases -------------------------------------------------------------------

echo
echo "=== E1/E2: the default on an earlier release's host - the fleet migration ==="
loopback_start E1
IF_MD5="$(md5 /etc/network/interfaces)"; RS_MD5="$(md5 /etc/resolv.conf)"; RH_MD5="$(md5 /etc/resolv.conf.head)"
ss_ip "${ARGS[@]}" --no-restart
check E1  '[ "$RC" = 0 ]' "rc=$RC :: $(tail -3 <<< "$OUT")"
check E1b 'hasx "$OUT" "network already configured; /etc/hosts updated, no restart needed"' "not the hosts-only path :: $(tail -3 <<< "$OUT")"
check E1c '! has "$OUT" "network configuration written"' "took the full path"
check E1d '[ "$(block_line)" = "$IP_LINE" ]' "block is '$(block_line)'"
check E1e 'has "$OUT" "now maps to $ADDR instead of 127.0.1.1"' "no migration notice"
check E1f 'has "$OUT" "hosts:     $ADDR $FQDN $SHORT"' "plan line missing"
check E1g '[ "$(md5 /etc/network/interfaces)" = "$IF_MD5" ] && [ "$(md5 /etc/resolv.conf)" = "$RS_MD5" ] && [ "$(md5 /etc/resolv.conf.head)" = "$RH_MD5" ]' \
    "the hosts-only path changed a network file"
after E1

ss_ip "${ARGS[@]}" --no-restart
check E2  'hasx "$OUT" "network already configured"' "second run not converged :: $(tail -3 <<< "$OUT")"
check E2b '! has "$OUT" "updated"' "second run rewrote /etc/hosts"
check E2c '! has "$OUT" "now maps"' "the migration notice repeated"
after E2

echo
echo "=== E3: --hosts-loopback goes back, through the hosts-only path ==="
ss_ip "${ARGS[@]}" --hosts-loopback --no-restart
check E3  'hasx "$OUT" "network already configured; /etc/hosts updated, no restart needed"' ":: $(tail -3 <<< "$OUT")"
check E3b '[ "$(block_line)" = "$LO_LINE" ]' "block is '$(block_line)'"
check E3c '! has "$OUT" "now maps"' "a notice for moving back to loopback"
after E3

echo
echo "=== E4/E5: a hand-written line wins, and the next run does not loop ==="
HAND="$(printf '%s %s %s' "$ADDR" "$FQDN" "$SHORT")"
printf '%s\n' "$HAND" | sudo tee -a /etc/hosts >/dev/null
ss_ip "${ARGS[@]}" --no-restart
check E4  'has "$OUT" "keeping the hand-written line: $HAND"' ":: $(tail -3 <<< "$OUT")"
check E4b '[ -z "$(block_line)" ]' "our block survived next to the hand-written line"
check E4c 'grep -qxF -- "$HAND" /etc/hosts' "the hand-written line was altered"
check E4d '! has "$OUT" "warning:"' "warned about a correct line :: $(grep warning: <<< "$OUT")"
check E4e '! awk '"'"'$1 == "127.0.1.1" { f = 1 } END { exit(f ? 0 : 1) }'"'"' /etc/hosts' "a 127.0.1.1 line is left"
after E4
ss_ip "${ARGS[@]}" --no-restart
check E5 'hasx "$OUT" "network already configured"' "not converged with a hand-written line :: $(tail -3 <<< "$OUT")"
after E5

echo
echo "=== E6: a stale hand-written line is kept, and warned about ==="
loopback_start E6
STALE_LINE="$(printf '%s %s %s' "$STALE" "$FQDN" "$SHORT")"
printf '%s\n' "$STALE_LINE" | sudo tee -a /etc/hosts >/dev/null
ss_ip "${ARGS[@]}" --no-restart
check E6  'has "$OUT" "maps $FQDN to $STALE, not $ADDR; left as written"' "no warning :: $(tail -3 <<< "$OUT")"
check E6b 'grep -qxF -- "$STALE_LINE" /etc/hosts' "the stale line was changed"
check E6c '[ -z "$(block_line)" ]' "our block survived"
after E6

echo
echo "=== E7: the full path still works, and still does not restart ==="
loopback_start E7
ss_ip "${SWAP[@]}" --no-restart
check E7  '[ "$RC" = 0 ]' "rc=$RC :: $(tail -3 <<< "$OUT")"
check E7b 'has "$OUT" "network configuration written"' "did not take the full path"
check E7c 'has "$OUT" "NOT restarting networking (--no-restart)"' "no --no-restart message"
check E7d '! has "$OUT" "/etc/hosts updated"' "took the hosts-only path for a network change"
check E7e '[ "$(block_line)" = "$IP_LINE" ]' "the full path wrote block '$(block_line)'"
after E7

echo
echo "=== E8: the same change through \`file\` leaves no temp file in /etc ==="
# Phase 1's leak, on the real path: cmd_file runs the task inside \$( ), where
# bash drops the EXIT trap. Before the fix this left three files behind.
restore
{
    printf 'network:\n  name: %s\n  ip: %s\n  gateway: %s\n  dns:\n' "$FQDN" "$ADDR_CIDR" "$GW"
    for (( i = ${#DNS[@]} - 1; i >= 0; i-- )); do printf '    - %s\n' "${DNS[$i]}"; done
    printf '  restart: false\n'
} > "$DOCS/e8.yaml"
STRAYS_BEFORE="$(strays)"
ss_file "$DOCS/e8.yaml"
check E8  '[ "$RC" = 0 ]' "rc=$RC :: $(tail -3 <<< "$OUT")"
check E8b 'grep -qE "^  network +ok$" <<< "$OUT"' "network task not ok :: $(tail -3 <<< "$OUT")"
check E8c 'has "$OUT" "network configuration written"' "the document did not take the full path"
check E8d '[ "$(strays)" = "$STRAYS_BEFORE" ]' "$(( $(strays) - STRAYS_BEFORE )) temp file(s) left in /etc"
after E8

echo
echo "=== E9: hosts: in a YAML document, both ways ==="
loopback_start E9
printf 'network:\n  name: %s\n  ip: %s\n  gateway: %s\n  dns:\n' "$FQDN" "$ADDR_CIDR" "$GW" > "$DOCS/e9.yaml"
for d in "${DNS[@]}"; do printf '    - %s\n' "$d" >> "$DOCS/e9.yaml"; done
printf '  restart: false\n' >> "$DOCS/e9.yaml"
ss_file "$DOCS/e9.yaml"
check E9  'has "$OUT" "/etc/hosts updated, no restart needed"' "no field: not the hosts-only path :: $(tail -3 <<< "$OUT")"
check E9b '[ "$(block_line)" = "$IP_LINE" ]' "no field: block is '$(block_line)'"
cp "$DOCS/e9.yaml" "$DOCS/e9b.yaml"; printf '  hosts: loopback\n' >> "$DOCS/e9b.yaml"
ss_file "$DOCS/e9b.yaml"
check E9c 'has "$OUT" "/etc/hosts updated, no restart needed"' "hosts: loopback: not the hosts-only path :: $(tail -3 <<< "$OUT")"
check E9d '[ "$(block_line)" = "$LO_LINE" ]' "hosts: loopback: block is '$(block_line)'"
after E9

echo
echo "=== E10: everything restored, nothing restarted ==="
restore
for f in "${MANAGED[@]}"; do
    s="$(snap_of "$f")"
    if [ -e "$s" ]; then
        check "E10-$(basename "$f")" '[ "$(md5 "$f")" = "$(md5 "$s")" ]' "differs from its snapshot after restore"
    fi
done
check E10h '[ "$(hostnamectl --static)" = "$HOST_BEFORE" ]' "static hostname is '$(hostnamectl --static)'"
check E10s '[ "$(strays)" = 0 ]' "$(strays) stray temp file(s) in /etc"
after E10

finish
