#!/usr/bin/env bash
# Fix 50-06 Phase 2: `folder log`. Spec cases 59-86.
#
# Needs a real docker daemon, like suites 19 and 25-27.
#
# Three things are asserted harder than the rest, because each is a way this
# command could look right and be wrong:
#
#   * --tail means the last N lines of the PROJECT. Docker counts per
#     container, so a naive pass-through returns N per service. Case 63
#     compares against a tail the suite computes itself, not a line count.
#   * The lines never travel through an argv. A thousand long lines in
#     --argjson overflow the kernel's per-argument limit -- on a real project,
#     never on a small fixture -- so there is a fixture that is big enough.
#   * --filter is a literal, and works INSIDE the tail window.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

gu_init /tmp/gu-flog
git_global_setup

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    skip "the whole folder log suite" "no docker daemon"
    gu_total
    exit $?
fi

P="$WORK/logs"       # four services, a known handful of lines
B="$WORK/big"        # enough output to overflow an argv, and one very long line
down() { ( cd "$1" 2>/dev/null && docker compose --profile '*' down --remove-orphans >/dev/null 2>&1 ) || true; }
cleanup() { down "$P"; down "$B"; sbin_restore; }
trap cleanup EXIT

nlines()  { printf '%s' "$LAST_OUT" | jq '.lines | length' 2>/dev/null; }
jtest()   { printf '%s' "$LAST_OUT" | jq -e "$1" >/dev/null 2>&1 && echo 1 || echo 0; }

mkdir -p "$P" "$B"
# `$$` is compose's escape for a literal `$`. stop_grace_period keeps `stop`
# and `down` from waiting ten seconds on a `sleep` that ignores SIGTERM.
cat > "$P/compose.yml" <<'YML'
services:
  web:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sh -c 'for i in 1 2 3; do echo "web $$i"; sleep 1; done; echo; echo "  indented ERROR here"; echo "abc literal"; echo "a.c dotted"; sleep 600'
  worker:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sh -c 'sleep 0.5; for i in 1 2 3; do echo "worker $$i"; sleep 1; done; echo "worker ERROR too"; sleep 600'
  web2:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sh -c 'echo "web2 only"; sleep 600'
  extra:
    image: alpine:3.20
    stop_grace_period: 1s
    profiles: [tools]
    command: sh -c 'echo "extra line"; sleep 600'
YML
cat > "$B/compose.yml" <<'YML'
services:
  gen:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sh -c 'i=0; while [ $$i -lt 1100 ]; do i=$$((i+1)); printf "line %s %0400d\n" $$i 0; done; sleep 600'
  long:
    image: alpine:3.20
    stop_grace_period: 1s
    command: sh -c 'head -c 20000 /dev/zero | tr "\0" a; echo; head -c 40000 /dev/zero | tr "\0" b; echo; yes € | head -n 7000 | tr -d "\n"; echo; yes € | head -n 2000 | tr -d "\n"; echo; printf "quote \" backslash \\\\ tab\tend\n"; sleep 600'
YML
( cd "$P" && docker compose --profile '*' up -d --quiet-pull >/dev/null 2>&1 )
( cd "$B" && docker compose up -d --quiet-pull >/dev/null 2>&1 )
sleep 7                                   # web and worker take ~3.5 s to finish talking
TOTAL_LINES=13                            # web 7, worker 4, web2 1, extra 1

# What the last <n> lines of the project are, worked out WITHOUT git-utils:
# every service's full log, tagged with its name, sorted by docker's own
# timestamp. This is the oracle for case 63.
expected_tail() {
    ( cd "$P" && for s in web worker web2 extra; do
          docker compose --profile '*' logs --no-color --no-log-prefix --timestamps "$s" 2>/dev/null \
              | sed "s/^\([^ ]*\) /\1 $s /"
      done ) | LC_ALL=C sort -s -k1,1 | tail -n "$1"
}

echo "=== 59: no arguments, in a compose folder ==="
OUT59="$(cd "$P" && bash "$GU" folder log --output-format json </dev/null 2>/dev/null)"; RC59=$?
check "59: exit 0" "$( [ "$RC59" -eq 0 ] && echo 1 || echo 0 )"
check "59: path is the current folder" \
    "$( printf '%s' "$OUT59" | jq -e --arg p "$P" '.path == $p' >/dev/null 2>&1 && echo 1 || echo 0 )"
check "59: every line of this small project, and not more than the default 100" \
    "$( printf '%s' "$OUT59" | jq -e --argjson n "$TOTAL_LINES" '(.lines | length) == $n' >/dev/null 2>&1 && echo 1 || echo 0 )"
check "59: status Ok" \
    "$( printf '%s' "$OUT59" | jq -e '.status.code == 0 and .status.status == "Ok"' >/dev/null 2>&1 && echo 1 || echo 0 )"

echo "=== 60-62: where it will and will not look ==="
run 5 "60: path does not exist -> 5" folder log "$WORK/nowhere" --output-format json
check "60: no document" "$( [ -z "$LAST_OUT" ] && echo 1 || echo 0 )"
mkdir -p "$WORK/plain"
run 14 "61: not a compose project -> 14" folder log "$WORK/plain" --output-format json
check "61: no document" "$( [ -z "$LAST_OUT" ] && echo 1 || echo 0 )"
# 61 again with docker unreachable: "is this a compose project" is a
# filesystem question and must be answered before docker is asked anything.
RC61="$(cd "$WORK" && DOCKER_HOST=unix:///nonexistent.sock bash "$GU" folder log "$WORK/plain" >/dev/null 2>&1; echo $?)"
check "61: still 14 with the daemon unreachable -- the folder test comes first" \
    "$( [ "$RC61" -eq 14 ] && echo 1 || echo 0 )"
check "62: there is no store at all on this host" "$( [ ! -e "$(store)" ] && echo 1 || echo 0 )"
run 0 "62: a compose folder git-utils has never heard of -> 0" folder log "$P" --output-format json
check "62: and reading it created no store" "$( [ ! -e "$(store)" ] && echo 1 || echo 0 )"
ALL="$LAST_OUT"

echo "=== 86, 78: the shape of a line ==="
check "86: every timestamp is 30 characters" "$(jtest '[.lines[].timestamp | length == 30] | all')"
check "86: and they never go backwards" "$(jtest '[.lines[].timestamp] | . == sort')"
check "86: each line is exactly {service, timestamp, text}" \
    "$(jtest '[.lines[] | keys_unsorted == ["service","timestamp","text"]] | all')"
check "78: an empty log line is an empty string" "$(jtest 'any(.lines[]; .service == "web" and .text == "")')"
check "78: leading spaces are kept" "$(jtest 'any(.lines[]; .text == "  indented ERROR here")')"

echo "=== 63: --tail is the last N lines of the PROJECT ==="
run 0 "63: --tail 5 -> 0" folder log "$P" --tail 5
check "63: exactly the five lines the oracle says, in the same order" \
    "$( [ "$LAST_OUT" = "$(expected_tail 5)" ] && echo 1 || echo 0 )"
run 0 "63: --tail 5 as json" folder log "$P" --tail 5 --output-format json
check "63: five lines, not five per service" "$( [ "$(nlines)" = "5" ] && echo 1 || echo 0 )"
run 0 "63: --tail=3 spelling" folder log "$P" --tail=3 --output-format json
check "63: three lines" "$( [ "$(nlines)" = "3" ] && echo 1 || echo 0 )"

echo "=== 64-65: the limits of --tail ==="
run 0 "64: --tail 1000 -> 0" folder log "$P" --tail 1000 --output-format json
run 2 "65: --tail 1001 -> 2" folder log "$P" --tail 1001
check "65: says what the range is" "$( printf '%s' "$LAST_ERR" | grep -q '1 to 1000' && echo 1 || echo 0 )"
run 2 "65: --tail 0 -> 2" folder log "$P" --tail 0
run 2 "65: --tail -1 -> 2" folder log "$P" --tail -1
# docker itself accepts this one silently and returns everything
run 2 "65: --tail abc -> 2" folder log "$P" --tail abc
run 2 "65: --tail '' -> 2" folder log "$P" --tail ''
run 2 "65: an absurdly long number is a 2, not a shell error" folder log "$P" --tail 99999999999999999999
check "65: with the same message as any other bad --tail" \
    "$( printf '%s' "$LAST_ERR" | grep -q '1 to 1000' && echo 1 || echo 0 )"
run 0 "65: a leading zero is decimal, not octal" folder log "$P" --tail 08 --output-format json
check "65: eight lines" "$( [ "$(nlines)" = "8" ] && echo 1 || echo 0 )"

echo "=== 66-69: services ==="
run 0 "66: --service web -> 0" folder log "$P" --service web --output-format json
check "66: only web's seven lines" "$(jtest '(.lines | length) == 7 and all(.lines[]; .service == "web")')"
run 0 "67: two services" folder log "$P" --service web --service=worker --output-format json
check "67: both, and nothing else" \
    "$(jtest '(.lines | length) == 11 and ([.lines[].service] | unique) == ["web","worker"]')"
run 5 "68: --service nosuch -> 5" folder log "$P" --service nosuch
check "68: names the service" "$( printf '%s' "$LAST_ERR" | grep -q "'nosuch'" && echo 1 || echo 0 )"
check "68: no document" "$( [ -z "$LAST_OUT" ] && echo 1 || echo 0 )"
# the whole name, never a substring: `we` is in `web`, `web2` and nothing else
run 5 "68: a substring of a real name is not a service" folder log "$P" --service we
run 2 "68: --service '' -> 2" folder log "$P" --service ''
run 0 "69: a service behind a profile, by name" folder log "$P" --service extra --output-format json
check "69: its one line" "$(jtest '.lines | length == 1 and .[0].text == "extra line"')"
check "69: and it is in the default too" \
    "$( printf '%s' "$ALL" | jq -e 'any(.lines[]; .service == "extra")' >/dev/null 2>&1 && echo 1 || echo 0 )"

echo "=== 70-72: --filter ==="
run 0 "70: --filter ERROR -> 0" folder log "$P" --filter ERROR --output-format json
check "70: the two ERROR lines, from two services" \
    "$(jtest '(.lines | length) == 2 and all(.lines[]; .text | contains("ERROR"))')"
# `a.c` as a regex would match "abc literal" as well. As a literal it does not.
run 0 "71: --filter a.c -> 0" folder log "$P" --filter a.c --output-format json
check "71: the dotted line only -- a literal, not a pattern" \
    "$(jtest '(.lines | length) == 1 and .lines[0].text == "a.c dotted"')"
run 0 "72: --filter error -> 0" folder log "$P" --filter error --output-format json
check "72: case-sensitive, so nothing" "$( [ "$(nlines)" = "0" ] && echo 1 || echo 0 )"
check "72: and an empty result is still a document with status Ok" "$(jtest '.status.code == 0 and .lines == []')"
run 0 "70: a filter that begins with a dash is a value" folder log "$P" --filter=-nothing-matches- --output-format json
check "70: and matches nothing" "$( [ "$(nlines)" = "0" ] && echo 1 || echo 0 )"
run 2 "70: --filter '' -> 2" folder log "$P" --filter ''

echo "=== 73-77: time values ==="
T1="$(printf '%s' "$ALL" | jq -r '.lines[] | select(.text == "web 1") | .timestamp')"
T2="$(printf '%s' "$ALL" | jq -r '.lines[] | select(.text == "web 2") | .timestamp')"
T3="$(printf '%s' "$ALL" | jq -r '.lines[] | select(.text == "web 3") | .timestamp')"
run 0 "73: --since 10m -> 0" folder log "$P" --since 10m --output-format json
check "73: everything is newer than ten minutes" "$( [ "$(nlines)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"
run 0 "73: --since 1h30m -> 0" folder log "$P" --since 1h30m --output-format json
run 0 "73: --until 1h -> 0" folder log "$P" --until 1h --output-format json
check "73: nothing is older than an hour" "$( [ "$(nlines)" = "0" ] && echo 1 || echo 0 )"
run 0 "74: --since <a timestamp this command printed> -> 0" folder log "$P" --service web --since "$T2" --output-format json
check "74: accepted, and that line is the FIRST one back -- the bound is inclusive" \
    "$( printf '%s' "$LAST_OUT" | jq -e --arg t "$T2" '.lines[0].timestamp == $t and .lines[0].text == "web 2"' >/dev/null 2>&1 && echo 1 || echo 0 )"
run 0 "75: --until the same timestamp -> 0" folder log "$P" --service web --until "$T2" --output-format json
check "75: that line is the LAST one back" \
    "$( printf '%s' "$LAST_OUT" | jq -e --arg t "$T2" '.lines[-1].timestamp == $t and (.lines | length) == 2' >/dev/null 2>&1 && echo 1 || echo 0 )"
run 0 "74: the same instant written with an offset" folder log "$P" --service web --since "${T2%Z}+00:00" --output-format json
check "74: gives the same first line" \
    "$( printf '%s' "$LAST_OUT" | jq -e '.lines[0].text == "web 2"' >/dev/null 2>&1 && echo 1 || echo 0 )"
run 2 "76: --since 1d -> 2" folder log "$P" --since 1d
check "76: the message shows both accepted shapes" \
    "$( printf '%s' "$LAST_ERR" | grep -q '18:00:55Z' && printf '%s' "$LAST_ERR" | grep -q '1h30m' && echo 1 || echo 0 )"
run 2 "76: a bare date -> 2" folder log "$P" --since 2026-11-23
run 2 "76: a time with no zone -> 2" folder log "$P" --since 2026-11-23T10:00:00
run 2 "76: unix seconds -> 2" folder log "$P" --since 1795456598
run 2 "76: --until garbage -> 2" folder log "$P" --until garbage
run 2 "76: --since= (empty) -> 2" folder log "$P" --since=
run 0 "77: --since later than --until -> 0" folder log "$P" --since "$T3" --until "$T1" --output-format json
check "77: an empty window is an empty list, not an error" "$( [ "$(nlines)" = "0" ] && echo 1 || echo 0 )"

echo "=== 155-156 (phase 6): a time value must also MEAN something ==="
# Every one of these matches the pattern and is refused by docker. Left to
# docker they came back as 10, "docker failed while reading" -- and over HTTP
# as a 500 -- for what is the caller's own bad argument.
for v in 2026-02-30T00:00:00Z 2026-02-29T00:00:00Z 2100-02-29T00:00:00Z 2026-04-31T00:00:00Z \
         2026-00-10T00:00:00Z 2026-13-01T00:00:00Z 2026-01-00T00:00:00Z 2026-01-32T00:00:00Z \
         2026-01-01T24:00:00Z 2026-01-01T23:60:00Z 2026-01-01T23:59:60Z \
         2026-01-01T00:00:00+24:00 2026-01-01T00:00:00-00:60; do
    run 2 "155: --since $v -> 2" folder log "$P" --since "$v"
done
run 2 "155: and for --until" folder log "$P" --until 2026-02-30T00:00:00Z
check "155: the message still shows what is accepted" "$( printf '%s' "$LAST_ERR" | grep -q '18:00:55Z' && echo 1 || echo 0 )"
# 08 and 09 are in there on purpose: they are not octal numbers.
for v in 2024-02-29T00:00:00Z 2000-02-29T00:00:00Z 2026-12-31T23:59:59.999999999Z \
         2026-08-09T08:09:09+23:59 0000-01-01T00:00:00Z; do
    run 0 "155: --since $v is a real instant -> 0" folder log "$P" --since "$v" --output-format json
done
# Go counts a duration in int64 nanoseconds: 9223372036 s is the last whole
# second that fits, however it is spelled.
for v in 9223372037s 2562047h47m17s 2562048h 153722868m 99999999999999999999h 1h99999999999s; do
    run 2 "156: --since $v is more than docker can count -> 2" folder log "$P" --since "$v"
done
run 2 "156: and for --until" folder log "$P" --until 2562048h
for v in 9223372036s 2562047h47m16s 153722867m 0s 0m0s 00000000000000000000000000000001h 1h1h1h 08m09s; do
    run 0 "156: --since $v -> 0" folder log "$P" --since "$v" --output-format json
done
check "156: and the last of those was applied, not just accepted: eight minutes back is everything" \
    "$( [ "$(nlines)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"

echo "=== 157 (phase 6): a service name with a newline in it ==="
# grep reads a pattern with a newline as several patterns, so this used to
# pass the whole-line test as `web` and then fail inside docker as a 10.
run 5 "157: 'nosuch<newline>web' -> 5, not 10" folder log "$P" --service $'nosuch\nweb'
run 5 "157: nor are two real names one name" folder log "$P" --service $'web\nworker'
run 0 "157: the two as two switches are still fine" folder log "$P" --service web --service worker --output-format json

echo "=== 84-85: output formats, and the alias ==="
run 0 "84: plain" folder log "$P"
check "84: one '<timestamp> <service> <text>' per line" \
    "$( [ "$(printf '%s\n' "$LAST_OUT" | grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]{18}Z (web|worker|web2|extra) ')" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"
check "84: and nothing but those lines" \
    "$( [ "$(printf '%s\n' "$LAST_OUT" | wc -l)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"
PLAIN="$LAST_OUT"
run 0 "84: text" folder log "$P" --output-format text
check "84: text is the document" "$( printf '%s' "$LAST_OUT" | grep -q '^lines:$' && echo 1 || echo 0 )"
run 0 "84: yaml" folder log "$P" --output-format yaml
check "84: yaml carries the path" "$( printf '%s' "$LAST_OUT" | grep -q "^path: $P\$" && echo 1 || echo 0 )"
run 2 "84: an invalid format -> 2" folder log "$P" --output-format xml
run 0 "85: folder logs" folder logs "$P"
check "85: identical to folder log" "$( [ "$LAST_OUT" = "$PLAIN" ] && echo 1 || echo 0 )"

echo "=== arguments ==="
run 2 "two paths -> 2" folder log "$P" "$B"
run 2 "unknown flag -> 2" folder log "$P" --follow
run 2 "--timeout 0 -> 2" folder log "$P" -t 0
run 0 "-h -> 0" folder log -h

echo "=== 79 and the argv trap: output that is actually large ==="
# Docker stores a line in 16384-byte chunks and, under --timestamps, prints a
# timestamp in front of every chunk. So a long line arrives as one line with
# extra timestamps sitting inside its text. These assert the text EXACTLY --
# a length check alone passed while the text was 31 characters too long.
run 0 "79: three lines longer than a chunk" folder log "$B" --service long --output-format json
check "79: five entries, not one per chunk" "$( [ "$(nlines)" = "5" ] && echo 1 || echo 0 )"
check "79: 20 000 bytes come back as 20 000 a's and nothing else" \
    "$(jtest '(.lines[0].text | length) == 20000 and (.lines[0].text | gsub("a"; "")) == ""')"
check "79: 40 000 bytes -- two chunk boundaries -- as 40 000 b's and nothing else" \
    "$(jtest '(.lines[1].text | length) == 40000 and (.lines[1].text | gsub("b"; "")) == ""')"
# 7000 three-byte characters: the chunk boundary falls INSIDE one of them.
# Docker's own log file already holds U+FFFD for each of that character's
# three stray bytes, so the printed chunk is not 16384 bytes long and a strip
# that only looked at exactly 16384 would leave the timestamp in. The damage
# to that one character is docker's and stays; the timestamp must still go.
check "79: a chunk boundary inside a multi-byte character: the timestamp is still removed" \
    "$(jtest '.lines[2].text | gsub("€"; "") | gsub("\ufffd"; "") == ""')"
check "79: the 6999 characters docker did not cut are intact" \
    "$(jtest '[.lines[2].text | scan("€")] | length == 6999')"
check "79: and only the cut one is lost -- three replacement characters, docker's own" \
    "$(jtest '[.lines[2].text | scan("\ufffd")] | length == 3')"
# The common case, and the one that matters most: a line SHORTER than a
# chunk but longer than 4 KiB, with non-ASCII text. `jq -R` reads raw input
# through a 4 KiB buffer and replaces any multi-byte character that
# straddles a boundary -- here the 31-byte timestamp in front of the text is
# what puts the characters out of step with the buffer. The JSON is built
# without jq -R for this reason, and this is the guard.
check "a 6 KB line of multi-byte text comes back exactly: 2000 characters, none replaced" \
    "$(jtest '(.lines[3].text | length) == 2000 and (.lines[3].text | gsub("€"; "")) == ""')"
check "quotes, backslashes and a tab survive the trip into JSON and back" \
    "$(jtest '.lines[4].text == "quote \" backslash \\ tab\tend"')"
check "79: no docker timestamp is left inside any text" \
    "$(jtest '[.lines[].text | test("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:") | not] | all')"
# The unfixable half, pinned so that it is known rather than assumed: docker
# counts CHUNKS towards --tail, so a tail that lands inside a long line
# returns that line's tail end. Counting chunks back from the end of this
# service's log: the quote line (1), the 2000-character line (1), then the
# 7000-character line, which is two. --tail 3 therefore gets only its second
# chunk, and --tail 4 gets both and the line comes back whole.
run 0 "79: --tail 3 lands inside the 7000-character line" folder log "$B" --service long --tail 3 --output-format json
check "79: three lines, the first only the TAIL END of that line -- docker counts chunks" \
    "$(jtest '(.lines | length) == 3 and (.lines[0].text | length) < 7000 and (.lines[0].text | length) > 1000')"
run 0 "79: --tail 4 reaches its first chunk too" folder log "$B" --service long --tail 4 --output-format json
check "79: still three lines, and now the first is the whole line" \
    "$(jtest '(.lines | length) == 3 and ([.lines[0].text | scan("€")] | length) == 6999')"
# 1000 lines of ~410 characters is ~450 KiB of JSON: more than three times the
# kernel's limit on a single argument. Passed through --argjson this fails
# with "Argument list too long"; passed by file and pipe it does not.
run 0 "1000 long lines -> 0" folder log "$B" --service gen --tail 1000 --output-format json
check "exactly 1000 of them" "$( [ "$(nlines)" = "1000" ] && echo 1 || echo 0 )"
check "the LAST thousand: the first is line 101" "$(jtest '.lines[0].text | startswith("line 101 ")')"
check "and the last is line 1100" "$(jtest '.lines[-1].text | startswith("line 1100 ")')"
check "every one of them whole" "$(jtest '[.lines[].text | length >= 400] | all')"
# --filter works INSIDE the tail window
run 0 "a line outside the window is not found by --filter" folder log "$B" --service gen --tail 10 --filter 'line 150 ' --output-format json
check "nothing: line 150 is not among the last ten" "$( [ "$(nlines)" = "0" ] && echo 1 || echo 0 )"
run 0 "the same filter with a window that reaches it" folder log "$B" --service gen --tail 1000 --filter 'line 150 ' --output-format json
check "one line" "$( [ "$(nlines)" = "1" ] && echo 1 || echo 0 )"
run 0 "both services, --tail 1000" folder log "$B" --tail 1000 --output-format json
check "1000 in total, not 1000 from each" "$( [ "$(nlines)" = "1000" ] && echo 1 || echo 0 )"

echo "=== 82-83: docker that cannot answer, or takes too long ==="
OUT82="$(cd "$WORK" && DOCKER_HOST=unix:///nonexistent.sock bash "$GU" folder log "$P" --output-format json </dev/null 2>"$WORK/err.log")"; RC82=$?
check "82: daemon unreachable -> 1" "$( [ "$RC82" -eq 1 ] && echo 1 || echo 0 )"
check "82: no document" "$( [ -z "$OUT82" ] && echo 1 || echo 0 )"
mkdir -p "$WORK/broken"
printf 'services:\n  web:\n    image: [oops\n' > "$WORK/broken/compose.yml"
run 1 "an unparseable compose file -> 1" folder log "$WORK/broken"
# A docker that answers everything except `logs`, which it sits on.
REAL_DOCKER="$(command -v docker)"
mkdir -p "$WORK/slowbin"
cat > "$WORK/slowbin/docker" <<EOF
#!/bin/sh
case " \$* " in *" logs "*) sleep 30 ;; esac
exec "$REAL_DOCKER" "\$@"
EOF
chmod +x "$WORK/slowbin/docker"
T0=$SECONDS
OUT83="$(cd "$WORK" && PATH="$WORK/slowbin:$PATH" bash "$GU" folder log "$P" -t 6 --output-format json </dev/null 2>"$WORK/err.log")"; RC83=$?
check "83: the timeout expiring -> 1, not 10" "$( [ "$RC83" -eq 1 ] && echo 1 || echo 0 )"
check "83: says it timed out" "$( grep -q 'timed out' "$WORK/err.log" && echo 1 || echo 0 )"
check "83: no partial document" "$( [ -z "$OUT83" ] && echo 1 || echo 0 )"
check "83: and it gave up on time, not after docker's thirty seconds" \
    "$( [ $((SECONDS - T0)) -lt 20 ] && echo 1 || echo 0 )"

echo "=== 80-81: stopped, then down ==="
( cd "$P" && docker compose --profile '*' stop >/dev/null 2>&1 )
run 0 "80: after stop -> 0" folder log "$P" --output-format json
check "80: the lines are still there" "$( [ "$(nlines)" = "$TOTAL_LINES" ] && echo 1 || echo 0 )"
down "$P"
run 0 "81: after down -> 0" folder log "$P" --output-format json
check "81: an empty list" "$(jtest '.lines == [] and .status.code == 0')"
run 0 "81: plain, after down" folder log "$P"
check "81: prints nothing" "$( [ -z "$LAST_OUT" ] && echo 1 || echo 0 )"

echo "=== nothing was left behind ==="
check "no temporary file survives a run" \
    "$( [ -z "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'git-utils-log.*' -user "$(id -un)" 2>/dev/null)" ] && echo 1 || echo 0 )"

gu_total
