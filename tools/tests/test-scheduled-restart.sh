#!/usr/bin/env bash
# Exercises the nightly restart CronJob's decision logic against staged states.
#
# The script under test stops production, so it is tested rather than reasoned
# about. The shim below answers every read from staged values and records the
# stop instead of delivering it, so the cases can run anywhere without being
# able to disconnect anyone.
#
# The script is extracted from the rendered chart rather than copied here, so
# the test cannot drift away from what actually ships.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template minecraft-fwb "$here/charts/minecraft-fwb" \
  -f "$here/charts/minecraft-fwb/values.yaml" \
  --set scheduledRestart.enabled=true \
  | python3 -c "
import sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'CronJob' and 'scheduled-restart' in doc['metadata']['name']:
        print(doc['spec']['jobTemplate']['spec']['template']['spec']['containers'][0]['args'][0])
" > "$work/restart.sh"
[ -s "$work/restart.sh" ] || fail "could not extract the restart script from the chart"

mkdir -p "$work/sa"
echo -n "test-ns" > "$work/sa/namespace"
sed -i "s|/var/run/secrets/kubernetes.io/serviceaccount/namespace|$work/sa/namespace|" "$work/restart.sh"

# Every wait in the copy under test is shortened, because this suite was two
# thirds of the whole CI critical path: 146s of a 231s tools-tests job, while
# the nine other jobs in the workflow finish inside 25s each. Almost all of it
# was spent sitting still.
#
# The restart poll is the bulk. One case stages a server that never comes back,
# and the only way the script can report that is to run its 120s deadline out.
# Shortening it is safe in a way the version-check deadlines were not: this
# shim is state-driven rather than count-driven -- FAKE_STATE_AFTER flips the
# moment `stopped` exists -- so the success case breaks on its first check and
# no case depends on getting a particular number of iterations. The margin
# argument that suite needed does not arise here.
#
# The counts are asserted before the literals move, the same convention the
# deadlines and sleeps already follow, so a new wait added to the job fails
# this suite rather than quietly adding two minutes back.
found="$(grep -c 'SECONDS + 120' "$work/restart.sh" || true)"
[ "$found" = "2" ] || fail "expected two 120s restart deadlines to shorten, found $found"
sed -i 's/SECONDS + 120/SECONDS + 6/' "$work/restart.sh"

found="$(grep -c '^ *sleep 3$' "$work/restart.sh" || true)"
[ "$found" = "2" ] || fail "expected two 3s restart poll sleeps to shorten, found $found"
sed -i 's/^\( *\)sleep 3$/\1sleep 0.2/' "$work/restart.sh"

# The signaling-port wait added for the NetherNet bind race: a 150s listen
# window polled every 4s, and a 90s wait for TIME_WAIT sockets polled every 10s.
for lit in 'SECONDS + 150' 'SECONDS + 90'; do
  found="$(grep -c "$lit" "$work/restart.sh" || true)"
  [ "$found" = "1" ] || fail "expected one '$lit' deadline to shorten, found $found"
done
sed -i 's/SECONDS + 150/SECONDS + 2/; s/SECONDS + 90/SECONDS + 2/' "$work/restart.sh"
for lit in 4 10; do
  found="$(grep -c "^ *sleep $lit\$" "$work/restart.sh" || true)"
  [ "$found" = "1" ] || fail "expected one ${lit}s sleep to shorten, found $found"
  sed -i "s/^\( *\)sleep $lit\$/\1sleep 0.2/" "$work/restart.sh"
done

# The settle after `send-command list`, waiting for the server to print its
# player line. The shim answers immediately, so every case paid two seconds for
# nothing.
found="$(grep -c '^ *sleep 2$' "$work/restart.sh" || true)"
[ "$found" = "1" ] || fail "expected one 2s player-count settle to shorten, found $found"
sed -i 's/^\( *\)sleep 2$/\1sleep 0.2/' "$work/restart.sh"

# The pause between attempts to read the packet statistics, which covers a new
# container not yet accepting exec. The shim answers or fails at once, so the
# two cases staging an unreadable file paid three of these each for nothing.
found="$(grep -c '^ *sleep 5$' "$work/restart.sh" || true)"
[ "$found" = "1" ] || fail "expected one 5s statistics retry sleep to shorten, found $found"
sed -i 's/^\( *\)sleep 5$/\1sleep 0.2/' "$work/restart.sh"

mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'SHIM'
#!/usr/bin/env bash
# Pod state is answered from FAKE_STATE until a stop has been recorded and
# FAKE_STATE_AFTER from then on, which is how a case stages what the restart
# poll sees without the test having to time anything.
if [[ "$1" == "exec" ]]; then
  # Recorded to files rather than printed, because every exec the script makes
  # is redirected to /dev/null -- the announcements deliberately so, since a
  # failed one must never fail the run.
  if [[ "$*" == *"send-command stop"* ]]; then
    echo "__STOP_CALLED__" >> "$STATE_DIR/calls"
    [[ "${FAKE_STOP_OK:-yes}" == "no" ]] && exit 2
    touch "$STATE_DIR/stopped"
    exit 0
  fi
  [[ "$*" == *"tellraw"* ]] && { echo "__TELLRAW__ $*" >> "$STATE_DIR/calls"; exit 0; }
  # The socket table the script reads to learn whether the signaling port
  # (31132 = 799C) is bound. FAKE_LISTEN: yes (default), no, unreadable, or
  # second = bound only once a second stop has been recorded, which is the
  # race the script heals. FAKE_TIME_WAIT=yes adds a TIME_WAIT socket on it.
  if [[ "$*" == *"/proc/net/tcp6"* ]]; then
    stops="$(grep -c __STOP_CALLED__ "$STATE_DIR/calls" 2>/dev/null || true)"
    [[ "${FAKE_LISTEN:-yes}" == "unreadable" ]] && exit 1
    printf '  sl  local_address rem_address st\n'
    case "${FAKE_LISTEN:-yes}" in
      yes) echo "   0: 00000000000000000000000000000000:799C 00000000000000000000000000000000:0000 0A" ;;
      second) [[ "${stops:-0}" -ge 2 ]] && echo "   0: 00000000000000000000000000000000:799C 00000000000000000000000000000000:0000 0A" ;;
    esac
    [[ "${FAKE_TIME_WAIT:-no}" == "yes" ]] && echo "   1: 0000000000000000FFFF0000FA06F40A:799C 0000000000000000FFFF0000E307F40A:DD0A 06"
    exit 0
  fi
  # The statistics file the server writes as it shuts down. Unset stands in a
  # realistic file; "none" stages a read that fails, as it would on a
  # container that is not yet accepting exec.
  if [[ "$*" == *"packet-statistics.txt"* ]]; then
    [[ "${FAKE_STATS:-}" == "none" ]] && exit 1
    printf '%s\n' "${FAKE_STATS:-Network Stats for the last 86400 seconds:

Total Sent Spatial Packets: 1000
Total Requested to Send Spatial Packets: 3000

Total Sent: 5000, 0B (1.00MB)
111 MoveActorDeltaPacket              1.00MB, Num 4000, Avg 16B
39  SetActorDataPacket                0.10MB, Num 500, Avg 17B}"
    exit 0
  fi
  exit 0
fi
if [[ "$1" == "get" ]]; then
  [[ "${FAKE_EXISTS:-yes}" == "no" ]] && exit 1
  [[ "$*" == *".ready"* ]] && { printf '%s' "${FAKE_READY:-true}"; exit 0; }
  if [[ "$*" == *"restartCount"* ]]; then
    # A pod that restarted while the stop waited, and has not moved since: a
    # baseline read before that wait mistakes it for the stop's own restart.
    if [[ -f "$STATE_DIR/owed-seen" && -n "${FAKE_STATE_WAITED:-}" ]]; then
      printf '%s' "$FAKE_STATE_WAITED"
      exit 0
    fi
    # Unset falls back to a default; set-but-empty stays empty, which is how a
    # case stages a read that failed rather than one that answered.
    if [[ -f "$STATE_DIR/stopped" ]]; then
      stops="$(grep -c __STOP_CALLED__ "$STATE_DIR/calls" 2>/dev/null || true)"
      [[ -z "${FAKE_STATE_AFTER+x}" && "${stops:-0}" -ge 2 ]] && { printf 'uid-1 %s' "$((3 + stops))"; exit 0; }
      printf '%s' "${FAKE_STATE_AFTER-uid-1 4}"
    else
      printf '%s' "${FAKE_STATE-uid-1 3}"
    fi
    exit 0
  fi
  exit 0
fi
[[ "$1" == "logs" ]] && { printf '%s\n' "${FAKE_LOGS:-There are 0/20 players online:}"; exit 0; }
exit 0
SHIM
chmod +x "$work/bin/kubectl"
# The save-hold Lease and the bridge's gauge are answered first, by the fake
# every job that takes the lock shares.
cat "$here/tools/tests/save-hold-shim.sh" "$work/bin/kubectl" > "$work/kubectl.full"
mv "$work/kubectl.full" "$work/bin/kubectl"
chmod +x "$work/bin/kubectl"

# LEAD_SECONDS=1 keeps the countdown out of the runtime while still walking the
# announcement path -- the milestone loop skips every milestone above the lead,
# which is the same branch a real 120s run takes for the ones it has passed.
#
# Bounded, because the failure that would hurt most here is a hang: the restart
# poll waits two minutes for a state change that a wedged case never produces,
# and the suite must report that rather than sit on it.
run() {
  local out
  out="$(timeout 200 env PATH="$work/bin:$PATH" STATE_DIR="$work/state" \
      SERVER_POD=server-0 SERVER_CONTAINER=server LEAD_SECONDS=1 \
      HOSTNAME=restart-job HOLD_LEASE=minecraft-fwb-save-hold HOLD_LEASE_SECONDS=2400 \
      HOLD_WAIT_SECONDS=2 HOLD_STOP_WAIT_SECONDS=2 HOLD_POLL_SECONDS=1 BRIDGE_PORT=8766 \
      "$@" bash "$work/restart.sh" 2>&1)" || true
  # The recorded exec calls are part of what a case asserts on, so they are
  # folded into the output the assertions match against.
  printf '%s\n%s' "$out" "$(cat "$work/state/calls" 2>/dev/null || true)"
}

reset() { rm -rf "$work/state"; mkdir -p "$work/state"; }

assert_contains() {
  local name="$1" needle="$2" out; shift 2
  reset
  out="$(run "$@")"
  [[ "$out" == *"$needle"* ]] || fail "$name: expected '$needle' in output, got: $out"
  echo "  ok: $name"
}

assert_missing() {
  local name="$1" needle="$2" out; shift 2
  reset
  out="$(run "$@")"
  [[ "$out" != *"$needle"* ]] || fail "$name: '$needle' appeared and must not have"
  echo "  ok: $name"
}

# The ordinary night. Nobody is on, so nothing is announced and the server is
# stopped straight away.
assert_contains "empty server restarts in place" '"event":"restarted"' \
  FAKE_LOGS="There are 0/20 players online:"
assert_missing "empty server announces nothing" "__TELLRAW__" \
  FAKE_LOGS="There are 0/20 players online:"

# Players online are warned first. The tellraw payload is checked for its JSON
# envelope because the encoding is the part that has broken before: an
# interpolated message with a quote in it produces rawtext the server rejects
# and no warning is delivered.
assert_contains "players online are warned" '__TELLRAW__' \
  FAKE_LOGS="There are 3/20 players online: a, b, c"
assert_contains "warning is encoded as rawtext" '{"rawtext":' \
  FAKE_LOGS="There are 3/20 players online: a, b, c"

# An unreadable count is not evidence of an empty server, and the two mistakes
# do not cost the same: a countdown nobody reads costs two minutes, a silent
# disconnect costs whatever someone was standing in.
assert_contains "unreadable player count still announces" '__TELLRAW__' \
  FAKE_LOGS="nothing that parses"

# Both skips must leave the server alone, and neither is a failure: the version
# check restarts this server too, and a run that lands while the container is
# coming back should stand down rather than stack a second stop on it.
assert_missing "absent pod is not stopped" "__STOP_CALLED__" FAKE_EXISTS=no
assert_contains "absent pod skips cleanly" '"event":"skipped"' FAKE_EXISTS=no
assert_missing "unready pod is not stopped" "__STOP_CALLED__" FAKE_READY=false
assert_contains "unready pod skips cleanly" '"event":"skipped"' FAKE_READY=false

# send-command exits 2 when the write never reached the server process. A stop
# that was not delivered has to fail the run rather than fall through to a poll
# that cannot succeed.
assert_contains "undelivered stop fails the run" '"event":"failed"' \
  FAKE_STOP_OK=no

# The regression this case exists for: an unreadable baseline used to make the
# first poll reading differ from it, so a restart that went perfectly was
# reported as a pod recreation -- the data-loss alarm -- and the run failed.
# Now the state is read before the stop is sent, and an empty answer stops the
# run while the server is still up.
assert_missing "unreadable state does not stop the server" "__STOP_CALLED__" \
  FAKE_STATE= FAKE_STATE_AFTER=
assert_contains "unreadable state fails the run" '"event":"failed"' \
  FAKE_STATE= FAKE_STATE_AFTER=

# A new pod UID means the world volume was unmounted and re-placed, which is
# the outcome that cost 11 .ldb files in August. It cannot be prevented by the
# time it is visible, so it is made loud instead of being reported as success.
assert_contains "pod recreation is reported as a failure" "pod was recreated" \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-2 0"

# An in-place restart is the counterpart: same UID, higher count, reported as
# the success it is.
assert_contains "same uid with a higher count is a success" "restartCount 3 -> 4" \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4"

# The statistics the server wrote on its way down are kept, as one structured
# line, because nothing else keeps them -- the file is overwritten at every
# shutdown and the backups copy only the world. The counters are asserted by
# value, not by presence, so a parser that silently drops them fails here.
assert_contains "the stopped process's network statistics are recorded" '"seconds": 86400' \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4"
assert_contains "the replication counters are parsed" '"move_actor_delta": 4000' \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4"

# Statistics are a by-product of a restart that has already succeeded. A read
# that fails must say so and must not turn that success into a failed run.
assert_contains "unreadable statistics are reported" "packet_statistics_unavailable" \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4" FAKE_STATS=none
assert_missing "unreadable statistics do not fail the run" '"event":"failed"' \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4" FAKE_STATS=none

# The race this job's second half exists for: a restarted NetherNet server whose
# signaling bind failed against the old process's TIME_WAIT sockets runs with
# nothing listening. The job must notice, stop it again, and report the bind.
assert_contains "a bound signaling port is reported" '"event":"listener_ok"' \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4"
assert_missing "a bound signaling port is not stopped twice" "__STOP_CALLED__
__STOP_CALLED__" \
  FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4"
assert_contains "a missing listener is reported" '"event":"listener_missing"' \
  FAKE_LISTEN=second FAKE_TIME_WAIT=yes FAKE_STATE="uid-1 3"
assert_contains "a missing listener stops the server a second time" "__STOP_CALLED__
__STOP_CALLED__" \
  FAKE_LISTEN=second FAKE_STATE="uid-1 3"
assert_contains "the second start binding the port ends the run as a success" '"event":"listener_ok"' \
  FAKE_LISTEN=second FAKE_STATE="uid-1 3"
assert_contains "a port that never binds fails the run" "still not listening after two restarts" \
  FAKE_LISTEN=no FAKE_STATE="uid-1 3"
assert_missing "a port that never binds is stopped no more than twice" "__STOP_CALLED__
__STOP_CALLED__
__STOP_CALLED__" \
  FAKE_LISTEN=no FAKE_STATE="uid-1 3"
assert_missing "an unreadable socket table does not restart again" "__STOP_CALLED__
__STOP_CALLED__" \
  FAKE_LISTEN=unreadable FAKE_STATE="uid-1 3"
assert_contains "an unreadable socket table is reported, not guessed" "is unverified" \
  FAKE_LISTEN=unreadable FAKE_STATE="uid-1 3"

# Saving held is the one state in which a stop never finishes, so a held
# save must never meet a stop, from either kind of holder: a backup or census
# job through the Lease, or a map snapshot through the bridge's gauge. A
# skipped night is not a failed Job, which would page.
lease_holder() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["spec"].get("holderIdentity", ""))' "$work/state/lease.json" 2>/dev/null || true; }
reset
STATE_DIR="$work/state" "$work/bin/kubectl" __stage_lease minecraft-fwb-backup-abc 0 3600
out="$(run FAKE_LOGS="There are 2/20 players online: a, b")"
[[ "$out" != *__STOP_CALLED__* ]] || fail "a stop was sent while a backup held saving: $out"
[[ "$out" == *'"event":"skipped_hold"'* && "$out" == *minecraft-fwb-backup-abc* ]] || fail "a skip for a held save did not name the holder: $out"
[[ "$out" != *__TELLRAW__* ]] || fail "players were warned of a restart that could not happen: $out"
[[ "$out" != *'"event":"failed"'* ]] || fail "a skipped night failed the run: $out"
[[ "$(lease_holder)" == minecraft-fwb-backup-abc ]] || fail "the backup's Lease was not left alone"
echo "  ok: a backup or census holding saving gets no stop and no countdown, and the night is skipped quietly"

assert_missing "a resume the bridge owes gets no stop" "__STOP_CALLED__" FAKE_OWED=1
assert_contains "a resume the bridge owes is named in the skip" "owes a save resume" FAKE_OWED=1
assert_missing "an unreadable bridge gauge gets no stop" "__STOP_CALLED__" FAKE_OWED=unreadable

# A map snapshot starting during the countdown: the pre-check passed, the
# stop's own check does not.
assert_missing "a map snapshot during the countdown gets no stop" "__STOP_CALLED__" \
  FAKE_OWED_AFTER=1 FAKE_LOGS="There are 2/20 players online: a, b"
assert_contains "players are told a restart was called off" "called off" \
  FAKE_OWED_AFTER=1 FAKE_LOGS="There are 2/20 players online: a, b"

# A snapshot that ends inside the wait only delays the night.
assert_contains "a map snapshot ending inside the wait still restarts" '"event":"restarted"' \
  HOLD_WAIT_SECONDS=10 HOLD_STOP_WAIT_SECONDS=10 FAKE_OWED_CALLS=1 FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4"

# The Lease outlives the run only if the run is killed or its stop was never
# seen to land; otherwise the next backup would wait out its whole lifetime.
reset
out="$(run FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 4")"
[[ "$out" == *'"event":"restarted"'* ]] || fail "the ordinary night did not restart: $out"
[[ -f "$work/state/lease.json" && -z "$(lease_holder)" ]] || fail "the restart did not release the save-hold Lease: $(cat "$work/state/lease.json" 2>/dev/null)"
echo "  ok: the restart takes the Lease and gives it back"

# The restart baseline is read once the stop holds the Lease, so a restart that
# lands while the stop waits for it cannot pass for the one the stop causes. The
# pod restarts while the stop waits (its guard call is the second, after the one
# that took the Lease for the countdown) and then stays put, so a stop that was
# never seen to restart the server has to say so; a baseline read ahead of the
# wait would count the earlier restart and report success.
reset
out="$(run HOLD_STOP_WAIT_SECONDS=10 FAKE_OWED_ON=2 FAKE_STATE="uid-1 3" FAKE_STATE_WAITED="uid-1 4")"
[[ "$out" == *"never restarted"* ]] || fail "a restart during the stop's wait passed for the stop's own: $out"
[[ "$out" != *'"event":"restarted"'* ]] || fail "a restart during the stop's wait was reported as the stop's: $out"
echo "  ok: a restart while the stop waits for the Lease is not counted as the stop's"

# The same for the second stop, which a missing signaling listener sends after
# the first restart has already been seen.
reset
out="$(run HOLD_STOP_WAIT_SECONDS=10 FAKE_OWED_ON=3 FAKE_LISTEN=second FAKE_STATE="uid-1 3" FAKE_STATE_WAITED="uid-1 5")"
[[ "$out" == *"second stop was delivered but"*"never restarted"* ]] || fail "a restart during the second stop's wait passed for the stop's own: $out"
echo "  ok: a restart while the second stop waits for the Lease is not counted as the stop's"

# The stop landed and the container never came back. Takes the full two-minute
# poll, which is why this case is last.
# The Lease stays with it: the server may still be shutting down, and a
# backup holding saving under that stop would wedge it.
reset
out="$(run FAKE_STATE="uid-1 3" FAKE_STATE_AFTER="uid-1 3")"
[[ "$out" == *"never restarted"* ]] || fail "a stop that never restarts did not fail: $out"
[[ "$(lease_holder)" == restart-job ]] || fail "a stop never seen to land gave the Lease back: $(cat "$work/state/lease.json" 2>/dev/null)"
echo "  ok: a stop that never restarts fails and keeps the Lease"

echo "PASS"
