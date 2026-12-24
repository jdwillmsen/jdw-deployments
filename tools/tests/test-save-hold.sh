#!/usr/bin/env bash
# Exercises the save-hold lock every FWB job that pauses saving or stops the
# server shares (charts/minecraft-fwb/templates/_save-hold.tpl).
#
# Two halves. The wiring: every such job carries the same rendered functions,
# the Lease name, a Lease lifetime equal to its own deadline, and RBAC pinned to
# that one Lease; the hold-wedge watchdog, the escape hatch for a hold nobody
# will resume, carries none of it. The behaviour: the functions, extracted from
# the render, run against a fake Lease store and a fake bridge gauge, and no
# console command is sent while anyone holds saving.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/minecraft-fwb"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

# Production's value files, plus the version check, which is off in production
# but carries the lock for whenever it is turned on.
helm template minecraft-fwb "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" \
  -f "$chart/values-console-bridge.yaml" -f "$chart/values-map-pack.yaml" \
  --set versionCheck.enabled=true > "$work/rendered.yaml"

python3 - "$work/rendered.yaml" "$work/lib.sh" <<'PY' || fail "a job that pauses saving or stops the server is not wired to the lock"
import re, sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
by = lambda kind, name: next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name)
lease = "minecraft-fwb-save-hold"

def lib(script):
    m = re.search(r"# --- save-hold lock: .*?# --- end save-hold lock ---\n", script, re.S)
    assert m, "no save-hold lock in the script"
    return m.group(0)

# (CronJob, container index or "init", script source, Role)
jobs = {
    "minecraft-fwb-scheduled-restart": "minecraft-fwb-scheduled-restart",
    "minecraft-fwb-listener-watchdog": "minecraft-fwb-listener-watchdog",
    "minecraft-fwb-version-check": "minecraft-fwb-version-check",
    "minecraft-fwb-backup": "minecraft-fwb-backup",
    "minecraft-fwb-census": "minecraft-fwb-census",
}
libs = set()
for cj_name, role_name in jobs.items():
    cj = by("CronJob", cj_name)
    job = cj["spec"]["jobTemplate"]["spec"]
    pod = job["template"]["spec"]
    if cj_name.endswith("-census"):
        c = pod["initContainers"][0]
        script = by("ConfigMap", "minecraft-fwb-census-snapshot")["data"]["snapshot.sh"]
    else:
        c = pod["containers"][0]
        script = c["args"][0]
    libs.add(lib(script))
    env = {e["name"]: e.get("value") for e in c["env"]}
    assert env["HOLD_LEASE"] == lease, (cj_name, env)
    # A holder killed at its deadline still runs its EXIT trap for its grace
    # period; the Lease must outlast that, and not by much more.
    grace = job["template"]["spec"].get("terminationGracePeriodSeconds", 30)
    assert int(env["HOLD_LEASE_SECONDS"]) == job["activeDeadlineSeconds"] + 60, (cj_name, env, job["activeDeadlineSeconds"])
    assert grace < 60, (cj_name, grace)
    assert env["BRIDGE_PORT"] == "8766", (cj_name, env)
    assert env["SERVER_CONTAINER"] == "minecraft-fwb-minecraft-bedrock", (cj_name, env)
    for k in ("HOLD_WAIT_SECONDS", "HOLD_POLL_SECONDS"):
        assert env[k].isdigit(), (cj_name, k, env)
    rules = by("Role", role_name)["rules"]
    leases = [r for r in rules if "leases" in r["resources"]]
    assert {"apiGroups": ["coordination.k8s.io"], "resources": ["leases"], "verbs": ["create"]} in leases, (cj_name, leases)
    assert {"apiGroups": ["coordination.k8s.io"], "resources": ["leases"], "resourceNames": [lease], "verbs": ["get", "update"]} in leases, (cj_name, leases)
    assert len(leases) == 2, (cj_name, leases)
    # Every stop and every hold goes through the lock.
    body = script.replace(lib(script), "")
    assert not re.search(r"send-command (stop|save hold)", body), (cj_name, re.findall(r".*send-command (?:stop|save hold).*", body))
assert len(libs) == 1, "the jobs carry different copies of the lock"
open(sys.argv[2], "w").write(libs.pop())

# The stoppers' own waits fit inside the deadlines they were sized against.
restart = by("CronJob", "minecraft-fwb-scheduled-restart")["spec"]["jobTemplate"]["spec"]
env = {e["name"]: e.get("value") for e in restart["template"]["spec"]["containers"][0]["env"]}
assert int(env["HOLD_WAIT_SECONDS"]) == 600, env
assert int(env["HOLD_WAIT_SECONDS"]) + 2 * int(env["HOLD_STOP_WAIT_SECONDS"]) + 1110 < restart["activeDeadlineSeconds"], (env, restart["activeDeadlineSeconds"])

# The escape hatch must stay free to act on a hold nobody will resume.
wedge = by("CronJob", "minecraft-fwb-hold-wedge-watchdog")["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
assert "save-hold lock" not in wedge["args"][0]
assert not [r for r in by("Role", "minecraft-fwb-hold-wedge-watchdog")["rules"] if "leases" in r["resources"]]

# The warning a skipped stop raises reads the line the jobs print.
cm = by("ConfigMap", "minecraft-fwb-save-hold-loki-rules")
assert cm["metadata"]["labels"] == {"loki_rule": "true"}
rule = yaml.safe_load(next(iter(cm["data"].values())))["groups"][0]["rules"][0]
assert rule["labels"]["severity"] == "warning", rule
assert '|= `"event":"skipped_hold"`' in rule["expr"], rule["expr"]
for container in ("scheduled-restart", "version-check", "watchdog"):
    assert re.search(r'container=~"([^"]*)"', rule["expr"]).group(1).split("|").count(container) == 1, (container, rule["expr"])
PY
echo "  ok: every stopper and pauser carries the same lock, a Lease lifetime of its deadline plus its exit grace, and pinned RBAC"
echo "  ok: the hold-wedge watchdog is left out, and a skipped stop raises a warning"

mkdir -p "$work/bin" "$work/state"
echo -n "test-ns" > "$work/ns"
{
  cat "$here/tools/tests/save-hold-shim.sh"
  cat <<'SHIM'
if [[ "$1" == exec && "$*" == *send-command* ]]; then
  all="$*"
  echo "sent: ${all##*send-command }" >> "$STATE_DIR/calls"
  [[ "${FAKE_SEND_OK:-yes}" == no ]] && exit 2
  exit 0
fi
exit 0
SHIM
} > "$work/bin/kubectl"
chmod +x "$work/bin/kubectl"

cat > "$work/harness.sh" <<EOF
set -uo pipefail
NS=test-ns SERVER_POD=server-0 SERVER_CONTAINER=server
. "$work/lib.sh"
if [[ "\$1" == release ]]; then hold_lease_release; exit; fi
then_release=""
if [[ "\$1" == then-release ]]; then then_release=1; shift; fi
pre() {
  echo "pre: \$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["spec"].get("holderIdentity", ""))' "\$STATE_DIR/lease.json")" >> "\$STATE_DIR/calls"
  return "\${PRE_RC:-0}"
}
[[ -n "\${PRE:-}" ]] && HOLD_BEFORE_SEND=pre
rc=0
hold_send "\$@" || rc=\$?
[[ -n "\$then_release" ]] && hold_lease_release
echo "rc=\$rc by=\$HOLD_BY"
EOF

stage() { env STATE_DIR="$work/state" "$work/bin/kubectl" __stage_lease "$@"; }
reset() { rm -rf "$work/state"; mkdir -p "$work/state"; }
out=""
# run [VAR=value...] -- <harness args>
run() {
  local envs=()
  while [[ "$1" != -- ]]; do envs+=("$1"); shift; done
  shift
  out="$(env PATH="$work/bin:$PATH" STATE_DIR="$work/state" HOSTNAME=job-a HOLD_LEASE=minecraft-fwb-save-hold \
      HOLD_LEASE_SECONDS=600 HOLD_POLL_SECONDS=1 BRIDGE_PORT= "${envs[@]}" timeout 60 bash "$work/harness.sh" "$@" 2>&1)" || fail "harness died: $out"
}
calls() { cat "$work/state/calls" 2>/dev/null || true; }
holder() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["spec"].get("holderIdentity", ""))' "$work/state/lease.json" 2>/dev/null || true; }
check() { [[ "$1" == "$2" ]] || fail "$3: wanted '$2', got '$1' (output: $out; calls: $(calls))"; }

reset; run -- 0 stop
check "$out" "rc=0 by=" "a free lock"; check "$(calls)" "sent: stop" "a free lock"; check "$(holder)" job-a "a free lock"
echo "  ok: with nothing held the command is sent and the Lease is created for this job"

reset; stage other-job 0 600; run -- 2 stop
check "${out%% *}" rc=1 "a live Lease"; check "$(calls)" "" "a live Lease"; check "$(holder)" other-job "a live Lease"
[[ "$out" == *"by=other-job"* ]] || fail "a live Lease did not name its holder: $out"
echo "  ok: a live Lease held by another job: nothing is sent, the holder is named and left alone"

reset; stage other-job 700 600; run -- 0 stop
check "$out" "rc=0 by=" "an expired Lease"; check "$(calls)" "sent: stop" "an expired Lease"; check "$(holder)" job-a "an expired Lease"
echo "  ok: an expired Lease is taken over, so a crashed holder cannot block anyone for good"

reset; stage job-a 300 600; run -- 0 stop
check "$out" "rc=0 by=" "this job's own Lease"
age="$(python3 -c 'import datetime, json, sys
r = json.load(open(sys.argv[1]))["spec"]["renewTime"]
t = datetime.datetime.strptime(r.split(".")[0], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc)
print(int((datetime.datetime.now(datetime.timezone.utc) - t).total_seconds()))' "$work/state/lease.json")"
(( age >= 290 )) || fail "a re-take renewed the Lease (renewed ${age}s ago), so a job killed at its deadline would outlast it"
echo "  ok: this job's own Lease is taken again without renewing it"

reset; echo 'not json' > "$work/state/lease.json"; run -- 0 stop
check "${out%% *}" rc=1 "an unreadable Lease"; check "$(calls)" "" "an unreadable Lease"
echo "  ok: an unreadable Lease is never taken"

reset; run FAKE_LEASE_WRITE=fail -- 0 stop
check "${out%% *}" rc=1 "a failed Lease write"; check "$(calls)" "" "a failed Lease write"
echo "  ok: a Lease that could not be written is not held, and nothing is sent"

reset; run BRIDGE_PORT=8766 FAKE_OWED=1 -- 2 stop
check "${out%% *}" rc=1 "a resume owed"; check "$(calls)" "" "a resume owed"; check "$(holder)" "" "a resume owed"
[[ "$out" == *"owes a save resume"* ]] || fail "an owed resume was not named: $out"
echo "  ok: a resume the bridge owes holds the stop back, and the Lease is given up when the wait ends"

reset; run BRIDGE_PORT=8766 FAKE_OWED=unreadable -- 0 stop
check "${out%% *}" rc=1 "an unreadable gauge"; check "$(calls)" "" "an unreadable gauge"
echo "  ok: an unreadable bridge gauge is treated as held"

reset; run BRIDGE_PORT=8766 FAKE_OWED_CALLS=2 -- 5 stop
check "$out" "rc=0 by=the console bridge, which owes a save resume" "a map snapshot that ends"
check "$(calls)" "sent: stop" "a map snapshot that ends"; check "$(cat "$work/state/guard-calls")" 3 "a map snapshot that ends"
echo "  ok: a map snapshot that ends inside the wait delays the stop, then lets it through"

reset; run BRIDGE_PORT=8766 FAKE_OWED=1 -- 0 stop
check "$(cat "$work/state/guard-calls")" 1 "no wait"
echo "  ok: a wait of zero checks once"

reset; run BRIDGE_PORT=8766 -- 0
check "$out" "rc=0 by=" "a wait with no command"; check "$(calls)" "" "a wait with no command"; check "$(holder)" job-a "a wait with no command"
echo "  ok: with no command it only waits, and keeps the Lease"

reset; run FAKE_SEND_OK=no -- 0 save hold
check "${out%% *}" rc=2 "an undelivered command"; check "$(holder)" job-a "an undelivered command"
echo "  ok: a command that may not have been delivered keeps the Lease for the caller to resume under"

reset; run PRE=1 -- 0 stop
check "$out" "rc=0 by=" "a before-send hook"; check "$(calls)" $'pre: job-a\nsent: stop' "a before-send hook"
reset; stage other-job 0 600; run PRE=1 -- 1 stop
check "${out%% *}" rc=1 "a before-send hook behind a live Lease"; check "$(calls)" "" "a before-send hook behind a live Lease"
reset; run PRE=1 PRE_RC=1 -- 0 stop
check "${out%% *}" rc=3 "a failed before-send hook"; check "$(calls)" "pre: job-a" "a failed before-send hook"
check "$(holder)" "" "a failed before-send hook"
echo "  ok: the before-send hook runs only once the Lease is this job's, and its failure sends nothing and gives the Lease back"

reset; run -- then-release 0 stop
check "$(holder)" job-a "release after a delivered stop"
reset; run FAKE_SEND_OK=no -- then-release 0 stop
check "$(holder)" job-a "release after a stop that may have been delivered"
reset; run -- then-release 0 save hold
check "$(holder)" "" "release after a hold"
reset; run BRIDGE_PORT=8766 FAKE_OWED=1 -- then-release 0 stop
check "$(holder)" "" "release after a stop the bridge held back"
reset; run BRIDGE_PORT=8766 FAKE_OWED=unreadable -- then-release 0 stop
check "$(holder)" "" "release after a stop an unreadable gauge held back"
reset; run BRIDGE_PORT=8766 FAKE_GUARD_RC=77 -- then-release 0 stop
check "$(holder)" "" "release after a resume that failed before the stop"
echo "  ok: a stop that may have reached the server keeps the Lease past release"

reset; stage other-job 0 600; run -- release
check "$(holder)" other-job "release by another job"
reset; stage job-a 0 600; run -- release
check "$(holder)" "" "release by the holder"
echo "  ok: only the holder releases the Lease"

# The guard itself, as the server container's sh runs it: no shim answers for
# it here, so its metric parsing and exit codes are what is under test.
HOSTNAME=guard bash -c '. "$1"; printf "%s" "$hold_guard_sh"' _ "$work/lib.sh" > "$work/guard.sh"
mkdir -p "$work/gbin"
cat > "$work/gbin/curl" <<'CURL'
#!/bin/sh
[ "$FAKE_CURL" = down ] && exit 7
printf '# HELP mc_console_bridge_snapshot_resume_owed 1 while a pause may be in place\n'
printf '# TYPE mc_console_bridge_snapshot_resume_owed gauge\n'
printf 'mc_console_bridge_snapshot_resume_owed %s\n' "$FAKE_GAUGE"
printf 'mc_console_bridge_snapshot_hold_active_seconds 0\n'
CURL
cat > "$work/gbin/send-command" <<'SEND'
#!/bin/sh
echo "$*" >> "$GUARD_LOG"
[ "$*" = "save resume" ] && [ "$FAKE_RESUME" = fail ] && exit 1
exit 0
SEND
chmod +x "$work/gbin/curl" "$work/gbin/send-command"
shells=(dash)
command -v busybox >/dev/null && shells+=(busybox)
# guard <gauge> <port> [command...]; prints "<exit code> <commands sent, |-joined>"
guard() {
  local gauge="$1" rc=0 sh=("$shell")
  shift
  [[ "$shell" == busybox ]] && sh+=(sh)
  : > "$work/guard.log"
  env PATH="$work/gbin:/usr/bin:/bin" GUARD_LOG="$work/guard.log" FAKE_GAUGE="$gauge" \
    "${sh[@]}" -c "$(cat "$work/guard.sh")" guard "$@" || rc=$?
  echo "$rc $(paste -sd'|' "$work/guard.log")"
}
for shell in "${shells[@]}"; do
  out="$(guard 0 8766 stop)"; check "$out" "0 save resume|stop" "$shell: a clear gauge before a stop"
  out="$(guard 0 8766 save hold)"; check "$out" "0 save hold" "$shell: a clear gauge before a hold"
  out="$(guard 0 8766)"; check "$out" "0 " "$shell: a clear gauge with no command"
  out="$(guard 1 8766 stop)"; check "$out" "75 " "$shell: an owed resume"
  out="$(guard 0.0 8766 stop)"; check "$out" "76 " "$shell: an unexpected gauge value"
  out="$(FAKE_CURL=down guard 0 8766 stop)"; check "$out" "76 " "$shell: an unreachable bridge"
  out="$(guard 1 '' stop)"; check "$out" "0 save resume|stop" "$shell: no bridge"
  out="$(FAKE_RESUME=fail guard 0 8766 stop)"; check "$out" "77 save resume" "$shell: an undelivered resume"
  echo "  ok: $shell: the real guard parses the gauge, resumes before a stop, and refuses on anything else"
done

echo PASS
