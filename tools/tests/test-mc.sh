#!/usr/bin/env bash
# Exercises tools/mc against a fake kubectl, so it runs in CI with no cluster.
#
# The interesting surface is the tellraw payload: it is built from arbitrary
# operator input and travels through two layers of quoting before a server
# parses it. The shim records what was actually sent so the encoding can be
# asserted rather than eyeballed.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
mc="$here/tools/mc"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'SHIM'
#!/usr/bin/env bash
case "$1" in
  get)
    # FAKE_POD stands a pod with a sidecar listed first in its status, ready
    # and never restarted, before a server that is neither.
    if [[ -n "${FAKE_POD:-}" && "$*" == *containerStatuses* ]]; then
      if [[ "$*" == *"containerStatuses[0].ready"* ]]; then printf 'true'
      elif [[ "$*" == *"containerStatuses[0].restartCount"* ]]; then printf '0'
      elif [[ "$*" == *"[?(@.name=='${FAKE_POD%-0}')].ready"* ]]; then printf 'false'
      elif [[ "$*" == *"[?(@.name=='${FAKE_POD%-0}')].restartCount"* ]]; then printf '4'
      fi
    else
      printf '%s' "${FAKE_GET:-${FAKE_POD:-server-0}}"
    fi ;;
  exec) shift; while [[ "$1" != "--" ]]; do shift; done; shift 2; printf '%s\n' "$*" >> "$CAPTURE" ;;
  logs)
    # FAKE_BINARY prepends a real NUL. It cannot come in through FAKE_LOGS:
    # bash discards null bytes in command substitution, so a fixture built
    # that way silently loses the very byte the test is about.
    # FAKE_NOISE buries the reply under that many lines of the map's live
    # layer, and the fake honours --tail and --since as the real one does: the
    # reply is FAKE_REPLY_AGE seconds old and the map's lines are newer, so a
    # reader that asks for the last 20 lines gets 20 map lines and no reply,
    # and one whose window is shorter than the reply's age gets none either.
    tail="" since=""
    for arg in "$@"; do
      [[ "$arg" == --tail=* ]] && tail="${arg#--tail=}"
      [[ "$arg" == --since=* ]] && since="${arg#--since=}"
    done
    since="${since%s}"
    # tools/mc sleeps two seconds between asking and reading, and each call
    # takes time of its own.
    age="${FAKE_REPLY_AGE:-5}"
    {
      if [[ -z "$since" || "$age" -le "$since" ]]; then
        [[ -n "${FAKE_BINARY:-}" ]] && printf 'noise \x00\x1b[0m binary\n'
        printf '%s\n' "${FAKE_LOGS:-There are 0/10 players online:}"
      fi
      for _ in $(seq 1 "${FAKE_NOISE:-0}"); do
        echo '[2026-10-06 00:34:20:607 INFO] [Scripting] MCMAP1 {"gen":28230,"kind":"tick","players":3,"mobs":362}'
      done
    } > "$CAPTURE.console"
    if [[ -n "$tail" ]]; then tail -n "$tail" "$CAPTURE.console"; else cat "$CAPTURE.console"; fi
    ;;
esac
exit 0
SHIM
chmod +x "$work/bin/kubectl"

# --- the payload encoding -------------------------------------------------
# Shell metacharacters must arrive as literal text. If the message were
# interpolated into the JSON as a string, this input would either break the
# payload or execute.
: > "$work/sent"
# shellcheck disable=SC2016  # literal $(...) is the input under test
hostile='he said "hi" \ then $(whoami) `id` } {'
env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
    FAKE_LOGS="No targets matched selector" bash "$mc" announce "$hostile" >/dev/null || true

payload="$(grep '^tellraw' "$work/sent" | tail -1 | sed 's/^tellraw @a //')"
[ -n "$payload" ] || fail "no tellraw payload was sent"
python3 -c "
import json, sys
p = json.loads(sys.argv[1])
assert 'rawtext' in p, 'Bedrock requires a top-level rawtext wrapper, got: %r' % p
text = p['rawtext'][0]['text']
assert '\$(whoami)' in text, 'shell substitution was not preserved literally: %r' % text
assert 'he said \"hi\"' in text, 'quotes were mangled: %r' % text
" "$payload" || fail "tellraw payload is not valid Bedrock rawtext"
echo "  ok: hostile input encodes to valid rawtext, literally"

# --- definitive outcomes --------------------------------------------------
out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
       FAKE_LOGS="No targets matched selector" bash "$mc" announce hello)"
grep -q "delivered: no" <<<"$out" || fail "an unreceived announce must not report success"
grep -q "nobody was online" <<<"$out" || fail "the reason for non-delivery must be stated"
echo "  ok: announce with no recipients reports why"

out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
       FAKE_LOGS='Syntax error: Unexpected ""' bash "$mc" announce hello || true)"
grep -q "the server rejected the payload" <<<"$out" || fail "a rejected payload must be reported as rejected"
echo "  ok: rejected payload is surfaced"

out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
       FAKE_LOGS="There are 0/10 players online:" bash "$mc" players)"
grep -q "online: none" <<<"$out" || fail "an empty player list must say so rather than print nothing"
echo "  ok: empty player list is explicit"

# Seen on 2026-12-25: a burst of fill commands buried the reply, and an empty
# server was reported while 26 players were on.
rc=0
out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
       FAKE_LOGS="[2026-12-25 06:12:15:004 INFO] 1 blocks filled" bash "$mc" players)" || rc=$?
[ "$rc" != 0 ] || fail "a missing reply must not exit 0"
grep -q "players: unknown" <<<"$out" || fail "a missing reply must read as unknown: $out"
! grep -q "online: none" <<<"$out" || fail "a missing reply must never read as an empty server: $out"
echo "  ok: a missing reply is unknown, not zero"

out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
       FAKE_LOGS="$(printf 'There are 3/10 players online:\n[2026-12-25 06:12:15:004 INFO] 1 blocks filled')" \
       bash "$mc" players)"
grep -q "players: 3" <<<"$out" || fail "the count must survive missing names: $out"
grep -q "online: unknown" <<<"$out" || fail "missing names must read as unknown: $out"
! grep -q "blocks filled" <<<"$out" || fail "a log line must not be listed as a player: $out"
echo "  ok: missing names do not hide the count"

# The Bedrock console log carries binary bytes. grep treats a stream with any
# as binary and prints "binary file matches" instead of the matching lines, so
# every parse built on it silently yields nothing -- observed live on
# 2026-09-08 as `players: 0` while four people were online. Intermittent by
# nature: it depends on whether the tail window happens to contain one, which
# is exactly why it needs a deterministic test rather than a live check.
out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
       FAKE_BINARY=1 FAKE_LOGS="$(printf 'There are 3/10 players online:\nAlice, Bob, Carol')" \
       bash "$mc" players)"
grep -q "players: 3" <<<"$out" || fail "a log containing binary bytes must still parse the player count"
grep -q "Alice" <<<"$out" || fail "a log containing binary bytes must still list players"
echo "  ok: a binary-bearing console log still parses"

# The map's live layer writes to the console several times a second. A reply
# looked for in the last 20 lines is gone within five seconds -- observed live
# on 2026-10-06 as `players: 0` with five people online, and as a nightly
# backup that could not find the server's answer to `save query`.
out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns FAKE_NOISE=100 \
       FAKE_LOGS="$(printf 'There are 3/10 players online:\nAlice, Bob, Carol')" \
       bash "$mc" players)"
grep -q "players: 3" <<<"$out" || fail "a reply buried under map lines must still be found: $out"
grep -q "Alice" <<<"$out" || fail "a player list buried under map lines must still be read: $out"

# FAKE_GET=true because the one answer the fake gives for every `get` is
# also what status reads as the pod's readiness, and it only asks who is
# online of a ready pod.
out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns FAKE_NOISE=100 FAKE_GET=true \
       FAKE_LOGS="There are 3/10 players online:" bash "$mc")"
grep -q "players: 3/10" <<<"$out" || fail "status must read the count through the map's lines: $out"

out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns FAKE_NOISE=100 \
       FAKE_LOGS="showcoordinates = true" bash "$mc" run gamerule showcoordinates)"
grep -q "showcoordinates = true" <<<"$out" || fail "run must show the server's reply, not five map lines: $out"
grep -q "MCMAP1" <<<"$out" && fail "run printed the map's own lines as the command's output: $out"

out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns FAKE_NOISE=100 \
       FAKE_LOGS="There are 3/10 players online:" bash "$mc" say hello)"
grep -q "recipients: 3/10" <<<"$out" || fail "say must count its recipients through the map's lines: $out"

# A sidecar's readiness says nothing of the server's.
out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns \
       FAKE_POD=rel-minecraft-bedrock-0 bash "$mc")"
grep -qx "ready: false" <<<"$out" || fail "status must report the server's readiness: $out"
grep -qx "restarts: 4" <<<"$out" || fail "status must report the server's restarts: $out"
echo "  ok: status reads the server container, not the first one listed"

# Most commands print nothing, so the window then holds only the map's lines.
out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns FAKE_NOISE=100 FAKE_REPLY_AGE=60 \
       bash "$mc" run gamerule showcoordinates true)" \
  || fail "run must succeed when the server prints no reply: $out"
grep -q "MCMAP1" <<<"$out" && fail "run printed the map's lines for a command with no reply: $out"
echo "  ok: replies are read through a console the map is writing to"

# --- errors ---------------------------------------------------------------
out="$(env PATH="$work/bin:$PATH" MC_NAMESPACE=test-ns bash "$mc" say 2>&1 || true)"
grep -q "^error:" <<<"$out" || fail "say with no message must error"
grep -q "^hint:" <<<"$out" || fail "an error must carry a next step"
echo "  ok: missing arguments error with a hint"

env PATH="$work/bin:$PATH" MC_NAMESPACE=test-ns bash "$mc" nonsense >/dev/null 2>&1 \
  && fail "an unknown command must exit non-zero"
echo "  ok: unknown command exits non-zero"

out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" MC_NAMESPACE=test-ns bash "$mc")"
grep -q "^pod:" <<<"$out" || fail "the default command must print live state"
grep -q "^help:" <<<"$out" || fail "the default command must offer next steps"
echo "  ok: no-args prints live state and next steps"

echo "PASS"
