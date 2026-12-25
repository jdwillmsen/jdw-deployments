#!/usr/bin/env bash
# Exercises what the backup exporter actually publishes, for both of the two
# payloads it can serve.
#
# The distinction under test is the one the rules downstream depend on: a
# producer that has written state, and a producer that has not. Both serve a
# timestamp and a size of zero in the never-written case, so the only thing
# separating "measured as empty" from "never measured" is the gauge asserted
# here. A backup that ran and wrote nothing must stay a critical page; a
# backup nobody has measured yet must not. Read from the rendered chart rather
# than restated, so the test cannot drift from what ships.
#
# httpd and the archive volume are both stubbed away. The subject is the
# refresh loop that builds the payload, not the web server that serves it.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'pkill -f "$work/exporter.sh" 2>/dev/null || true; rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template minecraft-fwb "$here/charts/minecraft-fwb" \
  -f "$here/charts/minecraft-fwb/values.yaml" \
  | python3 -c "
import sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'Deployment' and 'backup-exporter' in doc['metadata']['name']:
        print(doc['spec']['template']['spec']['containers'][0]['args'][0])
" > "$work/exporter.sh"
[ -s "$work/exporter.sh" ] || fail "could not extract the exporter script from the chart"

out="$work/out"
state="$work/state"
mkdir -p "$state" "$work/bin"
sed -i "s|^OUT=/run/metrics$|OUT=$out|; s|^SRC=/run/state/metrics.txt$|SRC=$state/metrics.txt|" "$work/exporter.sh"
grep -q "^OUT=$out\$" "$work/exporter.sh" || fail "could not redirect the exporter's output path"
grep -q "^SRC=$state/metrics.txt\$" "$work/exporter.sh" || fail "could not redirect the exporter's state path"

# The stub is what keeps httpd "alive" while the refresh loop writes the first
# payload; exec so that stopping it leaves no orphaned sleep behind.
cat > "$work/bin/httpd" <<'SHIM'
#!/usr/bin/env bash
exec sleep 60
SHIM
chmod +x "$work/bin/httpd"

# The refresh loop first sleeps once it has published, or declined to, so this
# marks a finished pass without guessing how long one takes. REFRESH_SECONDS is
# not what it sleeps: the loop counts single seconds.
cat > "$work/bin/sleep" <<'SHIM'
#!/usr/bin/env bash
[ "$1" = 1 ] && : > "$PASS_DONE"
exec /bin/sleep "$@"
SHIM
chmod +x "$work/bin/sleep"
export PASS_DONE="$work/pass-done"

# Returns once the exporter has finished a pass or exited. The cap only ends a
# hung run, so it is far longer than any pass.
await_pass() { # pid
  local i=0
  while [ ! -f "$PASS_DONE" ] && kill -0 "$1" 2>/dev/null; do
    [ "$i" -ge 1200 ] && fail "the exporter neither finished a pass nor exited"
    /bin/sleep 0.05
    i=$((i + 1))
  done
}

# One pass is all any case needs: the loop writes before it first sleeps.
run_exporter() {
  local runner
  rm -f "$out/metrics.txt" "$out/.metrics.tmp" "$PASS_DONE"
  env PATH="$work/bin:$PATH" \
      BACKUP_JOB="${BACKUP_JOB:-fwb-prd-backup}" \
      MAX_AGE_SECONDS="${MAX_AGE_SECONDS:-172800}" \
      REFRESH_SECONDS="${REFRESH_SECONDS-300}" PORT=9100 \
      bash "$work/exporter.sh" >"$work/last-stderr" 2>&1 &
  runner=$!
  await_pass "$runner"
  kill "$runner" 2>/dev/null || true
  pkill -f "$work/exporter.sh" 2>/dev/null || true
  wait "$runner" 2>/dev/null || true
}

published() { [ -f "$out/metrics.txt" ] && cat "$out/metrics.txt"; }

# A payload nothing has written to. Both contract gauges read zero -- kept
# deliberately, so a backup deployed and never run does not look healthy -- and
# the state gauge is what says those zeros were never measured.
rm -f "$state/metrics.txt"
run_exporter
body="$(published)" || fail "unreported state: nothing was published"
[[ "$body" == *'backup_state_reported{backup_job="fwb-prd-backup",artifact="world"} 0'* ]] \
  || fail "unreported state: expected backup_state_reported 0, got:"$'\n'"$body"
[[ "$body" == *'backup_last_success_timestamp_seconds{backup_job="fwb-prd-backup",artifact="world"} 0'* ]] \
  || fail "unreported state: the placeholder zeros must stay"
[[ "$body" == *'backup_last_artifact_bytes{backup_job="fwb-prd-backup",artifact="world"} 0'* ]] \
  || fail "unreported state: the placeholder zeros must stay"
[[ "$body" == *'backup_max_age_seconds{backup_job="fwb-prd-backup",artifact="world"} 172800'* ]] \
  || fail "unreported state: the producer's own budget must be published"
started="$(printf '%s\n' "$body" | sed -n 's/^backup_exporter_start_time_seconds{[^}]*} //p')"
[[ "$started" =~ ^[0-9]+$ ]] || fail "unreported state: start time is not a number: '$started'"
[ "$started" -gt 1700000000 ] || fail "unreported state: start time '$started' is not a plausible clock reading"
echo "  ok: a producer that has never reported publishes zeros and says they are placeholders"

# The same zeros, this time measured. Identical contract gauges, opposite
# meaning -- and the only difference on the wire is the state gauge. This is
# the case that must stay a critical page.
cat > "$state/metrics.txt" <<'STATE'
backup_last_success_timestamp_seconds{backup_job="fwb-prd-backup",artifact="world"} 1000000000
backup_last_artifact_bytes{backup_job="fwb-prd-backup",artifact="world"} 0
backup_max_age_seconds{backup_job="fwb-prd-backup",artifact="world"} 172800
STATE
run_exporter
body="$(published)" || fail "reported empty artifact: nothing was published"
[[ "$body" == *'backup_state_reported{backup_job="fwb-prd-backup",artifact="world"} 1'* ]] \
  || fail "reported empty artifact: expected backup_state_reported 1, got:"$'\n'"$body"
[[ "$body" == *'backup_last_artifact_bytes{backup_job="fwb-prd-backup",artifact="world"} 0'* ]] \
  || fail "reported empty artifact: the producer's own reading must be served verbatim"
echo "  ok: a measured zero-byte artifact is served as reported, not as a placeholder"

# An empty state file is not state. The mount resolves empty whenever the
# ConfigMap is absent, which is what turned "missing" into "zero" silently in
# the first place, so the fallback has to label itself the same way.
: > "$state/metrics.txt"
run_exporter
body="$(published)" || fail "empty state file: nothing was published"
[[ "$body" == *'backup_state_reported{backup_job="fwb-prd-backup",artifact="world"} 0'* ]] \
  || fail "empty state file: an unwritten mount must publish 0, got:"$'\n'"$body"
echo "  ok: an empty state mount is unreported state, not a reading of zero"

# The publish gate. A source read that dies partway leaves bytes behind, and a
# payload carrying the contract gauges but not the state gauge would read
# downstream as a producer that never adopted it -- restoring the ambiguity
# this whole change removes. Nothing may be published unless the state gauge
# made it in.
cat > "$state/metrics.txt" <<'STATE'
backup_last_success_timestamp_seconds{backup_job="fwb-prd-backup",artifact="world"} 1000000000
STATE
cat > "$work/bin/cat" <<'SHIM'
#!/usr/bin/env bash
head -c 40 "$1"
exit 1
SHIM
chmod +x "$work/bin/cat"
run_exporter
[ -f "$out/metrics.txt" ] && fail "truncated read: a payload with no state gauge was published:"$'\n'"$(cat "$out/metrics.txt")"
echo "  ok: a payload whose state gauge is missing is never published"
rm -f "$work/bin/cat"

# The refresh interval is guarded the same way: a value the loop cannot compare
# would make it spin without sleeping.
for bad in "60s" "0" ""; do
  REFRESH_SECONDS="$bad" run_exporter
  [ -f "$out/metrics.txt" ] && fail "bad interval '$bad': the exporter published instead of refusing to start"
  grep -q "FATAL: REFRESH_SECONDS" "$work/last-stderr" || fail "bad interval '$bad': expected a fatal error, got:"$'\n'"$(cat "$work/last-stderr")"
done
echo "  ok: an unusable refresh interval stops the exporter rather than spinning"

# The startup guard, which the state gauge now sits behind: a budget that
# cannot be formatted would reject the whole scrape, so the pod refuses to
# start instead of serving a payload Prometheus will drop.
MAX_AGE_SECONDS="not-a-number" run_exporter
[ -f "$out/metrics.txt" ] && fail "bad budget: the exporter published instead of refusing to start"
grep -q "FATAL: MAX_AGE_SECONDS" "$work/last-stderr" || fail "bad budget: expected a fatal error, got:"$'\n'"$(cat "$work/last-stderr")"
echo "  ok: an unformattable budget stops the exporter rather than poisoning the scrape"

# The watchdog. The shell must stay PID 1 with httpd as a child, so that either
# half dying ends the container and a pod stop does not wait out the grace
# period. (A PID 1 httpd cannot be killed from inside its own PID namespace,
# which is what made the old `kill 1` a no-op; the stub below cannot show that,
# so what is asserted is the shape that avoids it.)
await_exit() { # pid seconds -> returns 0 once the pid is gone
  local i=0
  while kill -0 "$1" 2>/dev/null; do
    [ "$i" -ge $(($2 * 20)) ] && return 1
    sleep 0.05
    i=$((i + 1))
  done
}
start_exporter() {
  rm -f "$out/metrics.txt" "$out/.metrics.tmp" "$state/metrics.txt" "$HTTPD_PID_FILE" "$PASS_DONE"
  env PATH="$work/bin:$PATH" BACKUP_JOB=fwb-prd-backup MAX_AGE_SECONDS=172800 \
      REFRESH_SECONDS="${REFRESH_SECONDS:-300}" PORT=9100 bash "$work/exporter.sh" >"$work/last-stderr" 2>&1 &
  runner=$!
  await_pass "$runner"
  local i=0
  while [ ! -s "$HTTPD_PID_FILE" ] && [ "$i" -lt 1200 ]; do sleep 0.05; i=$((i + 1)); done
  [ -f "$out/metrics.txt" ] || fail "watchdog: the exporter never published"
}

# httpd dying takes the container down, non-zero.
cat > "$work/bin/httpd" <<'SHIM'
#!/usr/bin/env bash
echo $$ > "$HTTPD_PID_FILE"
exec sleep 600
SHIM
export HTTPD_PID_FILE="$work/httpd.pid"
start_exporter
httpd_pid="$(cat "$HTTPD_PID_FILE")"
kill "$httpd_pid"
await_exit "$runner" 5 || { kill -9 "$runner" 2>/dev/null; fail "watchdog: httpd died and the exporter kept running"; }
rc=0; wait "$runner" || rc=$?
[ "$rc" -ne 0 ] || fail "watchdog: httpd died but the exporter exited 0"
grep -q "FATAL: httpd exited" "$work/last-stderr" || fail "watchdog: httpd's death was not reported"
echo "  ok: httpd dying ends the container with a failure"

# The refresh loop failing takes the container down, and httpd with it.
cat > "$work/bin/mv" <<'SHIM'
#!/usr/bin/env bash
[ -e "$MV_FAIL_FILE" ] && exit 1
exec /bin/mv "$@"
SHIM
chmod +x "$work/bin/mv"
export MV_FAIL_FILE="$work/mv-fail"
rm -f "$MV_FAIL_FILE"
REFRESH_SECONDS=1 start_exporter
httpd_pid="$(cat "$HTTPD_PID_FILE")"
touch "$MV_FAIL_FILE"
await_exit "$runner" 6 || { kill -9 "$runner" 2>/dev/null; kill "$httpd_pid" 2>/dev/null; fail "watchdog: the loop failed and the exporter kept running"; }
rc=0; wait "$runner" || rc=$?
[ "$rc" -ne 0 ] || fail "watchdog: the loop failed but the exporter exited 0"
kill "$httpd_pid" 2>/dev/null || true
rm -f "$work/bin/mv" "$MV_FAIL_FILE"
echo "  ok: the refresh loop failing ends the container with a failure"

# A stop signal ends it promptly and cleanly, and leaves no httpd behind.
start_exporter
httpd_pid="$(cat "$HTTPD_PID_FILE")"
kill -TERM "$runner"
await_exit "$runner" 3 || { kill -9 "$runner" 2>/dev/null; fail "watchdog: SIGTERM did not stop the exporter promptly"; }
rc=0; wait "$runner" || rc=$?
[ "$rc" -eq 0 ] || fail "watchdog: SIGTERM exited $rc, expected 0"
await_exit "$httpd_pid" 3 || fail "watchdog: httpd outlived the exporter"
echo "  ok: SIGTERM stops the exporter and httpd promptly"

echo "all backup exporter cases passed"
