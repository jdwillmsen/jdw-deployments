#!/usr/bin/env bash
# Exercises the volume-recovery CronJob's decisions against staged pod states,
# and checks that it can only report: neither its script nor its Role may
# delete or change anything.
#
# The script is extracted from the rendered chart rather than copied here, so
# the test cannot drift away from what actually ships.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/minecraft-fwb"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template minecraft-fwb "$chart" -f "$chart/values.yaml" \
  --set volumeRecovery.enabled=true > "$work/render.yaml"

# Writes the script and its signature, and checks what the rest of the render
# promises about it.
python3 - "$work/render.yaml" "$work" <<'PY' || fail "the rendered chart is not what the recovery job needs"
import shlex, sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
def one(kind, suffix):
    return next(d for d in docs if d["kind"] == kind and d["metadata"]["name"].endswith(suffix))
job = one("CronJob", "-volume-recovery")
c = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
env = {e["name"]: e.get("value") for e in c["env"]}
open(sys.argv[2] + "/recovery.sh", "w").write(c["args"][0])
open(sys.argv[2] + "/signature", "w").write(env["SIGNATURE"])

sts = next(d for d in docs if d["kind"] == "StatefulSet" and d["metadata"]["name"] == env["SERVER_STATEFULSET"])
names = [x["name"] for x in sts["spec"]["template"]["spec"]["containers"]]
assert env.get("SERVER_CONTAINER") in names, "SERVER_CONTAINER %r is not one of %s" % (env.get("SERVER_CONTAINER"), names)

granted = {(res, verb) for r in one("Role", "-volume-recovery")["rules"] for res in r["resources"] for verb in r["verbs"]}
allowed = {("pods", "get"), ("pods/log", "get"), ("statefulsets", "get"), ("events", "create")}
assert granted == allowed, "the Role grants %s, want exactly %s" % (sorted(granted), sorted(allowed))

rules = yaml.safe_load(one("ConfigMap", "-volume-recovery-loki-rules")["data"]["minecraft-fwb-volume-recovery.yaml"])
rules = {r["alert"]: r for r in rules["groups"][0]["rules"]}
assert len(rules) == 2, sorted(rules)
for name, r in rules.items():
    expr = r["expr"].strip()
    assert expr.startswith("count(sum by (run) (") and expr.endswith("| json run=\"run\" [16m]))) >= 3"), \
        "%s must need three runs, not three lines: %s" % (name, expr)
    assert 'container="%s"' % c["name"] in r["expr"], name
    assert r["labels"]["severity"] == "critical" and r["labels"]["tenant"] == "jdwillmsen", name
    for event in ("read_only_volume", "stale_revision"):
        if '"%s"' % event in r["expr"]:
            assert event in c["args"][0], "the script never reports " + event
PY
[ -s "$work/recovery.sh" ] || fail "could not extract the recovery script from the chart"

# A delete that no staged state reaches would still be one edit from running.
if grep -nE 'kubectl +(delete|patch|replace|apply|scale|rollout|drain|evict|exec)|send-command' "$work/recovery.sh"; then
  fail "the recovery script must only read and report"
fi

mkdir -p "$work/sa" "$work/bin"
echo -n "test-ns" > "$work/sa/namespace"
sed -i "s|/var/run/secrets/kubernetes.io/serviceaccount/namespace|$work/sa/namespace|" "$work/recovery.sh"

cat > "$work/bin/kubectl" <<'SHIM'
#!/usr/bin/env bash
case "$1" in
  get)
    server="[?(@.name=='server')]"
    if [[ "$*" == *state.running.startedAt* ]]; then
      [[ "$*" != *"$server.state.running.startedAt"* ]] || printf '%s' "${FAKE_RUNNING-2026-01-01T00:00:00Z}"
      [[ "$*" != *"$server.state.terminated.exitCode"* ]] || printf '%s' "${FAKE_TERMINATED:-}"
      [[ "$*" != *"$server.lastState.terminated.exitCode"* ]] || printf '%s' "${FAKE_LAST:-}"
      exit "${FAKE_STARTED_RC:-0}"
    fi
    if [[ "$2" == statefulset ]]; then
      [[ "${FAKE_STS_RC:-0}" == 0 ]] || { echo "error: the StatefulSet cannot be read" >&2; exit "$FAKE_STS_RC"; }
      printf '%s' "${FAKE_UPDATE_REV-rev-current}"
      exit 0
    fi
    [[ "${FAKE_POD_RC:-0}" == 0 ]] || { echo "error: the pod cannot be read" >&2; exit "$FAKE_POD_RC"; }
    # As kubectl does: a missing object is an error unless it is told otherwise.
    if [[ "${FAKE_EXISTS:-yes}" == "no" ]]; then
      [[ "$*" == *--ignore-not-found* ]] && exit 0
      exit 1
    fi
    # A sidecar is listed first and is always ready, so a read by position sees
    # it and not the server.
    ready=""
    [[ "$*" != *"containerStatuses[0]"* ]] || ready=true
    [[ "$*" != *"$server.ready"* ]] || ready="${FAKE_READY:-true}"
    printf 'server-0|%s|%s' "$ready" "${FAKE_POD_REV-rev-current}"
    exit 0 ;;
  logs)
    # Logs without the server named are a sidecar's, which say nothing of it.
    if [[ "$*" == *--previous* ]]; then
      [[ "${FAKE_PREVIOUS_RC:-0}" == 0 ]] || { echo "previous terminated container not found" >&2; exit "$FAKE_PREVIOUS_RC"; }
      [[ "$*" == *"-c server "* ]] && printf '%s\n' "${FAKE_PREVIOUS_LOGS-${FAKE_LOGS:-}}"
    else
      [[ "${FAKE_LIVE_RC:-0}" == 0 ]] || { echo "error: the live log cannot be read" >&2; exit "$FAKE_LIVE_RC"; }
      [[ "$*" == *"-c server "* ]] && printf '%s\n' "${FAKE_LOGS:-}"
    fi
    exit 0 ;;
  create) cat >> "$STATE_DIR/events"; exit "${FAKE_CREATE_RC:-0}" ;;
  *) echo "$*" >> "$STATE_DIR/forbidden"; exit 1 ;;
esac
SHIM
chmod +x "$work/bin/kubectl"

run() {
  rm -rf "$work/state"; mkdir -p "$work/state"
  local out rc=0
  out="$(timeout 20 env PATH="$work/bin:$PATH" STATE_DIR="$work/state" \
      SERVER_POD=server-0 SERVER_STATEFULSET=server SERVER_CONTAINER=server \
      SIGNATURE="$(cat "$work/signature")" REPORT_SECONDS=0 HOSTNAME=run-a "$@" bash "$work/recovery.sh" 2>&1)" || rc=$?
  [ "$rc" -eq "${WANT_RC:-0}" ] || fail "the job exited $rc, want ${WANT_RC:-0}: $out"
  [ ! -e "$work/state/forbidden" ] || fail "the job did more than read and report: $(cat "$work/state/forbidden")"
  printf '%s\n' "$out"
  cat "$work/state/events" 2>/dev/null || true
}

reports() {
  local name="$1" event="$2" out; shift 2
  out="$(run "$@")"
  [[ "$out" == *"\"event\":\"$event\",\"pod\":\"server-0\""* ]] || fail "$name: expected $event: $out"
  grep -q '"kind":"Event"' <<<"$out" || fail "$name: no Kubernetes event: $out"
  python3 -c 'import json,sys; json.loads(sys.argv[1])' "$(grep '"kind":"Event"' <<<"$out")" \
    || fail "$name: the event is not valid JSON"
  echo "  ok: $name"
}

quiet() {
  local name="$1" out; shift
  out="$(run "$@")"
  if [[ "$out" == *read_only_volume* || "$out" == *stale_revision* || "$out" == *'"kind":"Event"'* ]]; then
    fail "$name: must report nothing: $out"
  fi
  echo "  ok: $name"
}

ro='server.properties: Read-only file system'
for line in "$ro" \
    "/opt/bedrock-entry.sh: line 12: server.properties: Read-only file system" \
    "cp: cannot create regular file 'allowlist.json': Read-only file system" \
    "open server.properties: read-only file system" \
    "Failed to write server.properties: Read-only file system"; do
  reports "read-only volume: $line" read_only_volume FAKE_READY=false FAKE_LOGS="$line"
done

# Name tags and chat are the players' to choose and reach the server's log.
for line in \
    '[2026-01-01 00:00:00:000 INFO] [Scripting] MCMAP1 {"t":"cat","n":"Read-only file system"}' \
    '[2026-01-01 00:00:00:000 INFO] [Scripting] MCMAP1 {"n":"x: Read-only file system' \
    'MCMAP1 {"n":"cp: Read-only file system"}' \
    'Read-only file system' \
    'Alice, open: Read-only file system, Bob'; do
  quiet "player text is not the volume: $line" FAKE_READY=false FAKE_LOGS="$line"
done

out="$(run FAKE_READY=false FAKE_LOGS="$ro" REPORT_SECONDS=4)"
[ "$(grep -c '"event":"read_only_volume".*"run":"run-a"' <<<"$out")" -ge 2 ] \
  || fail "a finding must be repeated for the log shipper: $out"
[ "$(grep -c '"kind":"Event"' <<<"$out")" = 1 ] || fail "one Kubernetes event per run: $out"
echo "  ok: a finding is repeated, with its run, and recorded once"
reports "a match early in a long log is kept" read_only_volume \
  FAKE_READY=false FAKE_LOGS="$ro"$'\n'"$(head -c 100000 /dev/zero | tr '\0' x)"
reports "superseded revision" stale_revision FAKE_READY=false FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new
reports "read-only outranks a superseded revision" read_only_volume \
  FAKE_READY=false FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new FAKE_LOGS="$ro"
reports "a refused event still logs the finding" read_only_volume FAKE_READY=false FAKE_LOGS="$ro" FAKE_CREATE_RC=1

# A log that cannot be read says nothing about the volume, so neither other
# cause may be named, and the failed Job is what raises the alert.
unknown() {
  local name="$1" out; shift
  out="$(WANT_RC=1 run "$@")" || fail "$name: $out"
  [[ "$out" == *'"event":"volume_unknown","pod":"server-0"'* ]] || fail "$name: expected volume_unknown: $out"
  if [[ "$out" == *'"event":"ignored"'* || "$out" == *stale_revision* || "$out" == *ServerStaleRevision* ]]; then
    fail "$name: must not name another cause: $out"
  fi
  grep -q '"reason":"WorldVolumeUnknown"' <<<"$out" || fail "$name: no Kubernetes event: $out"
  echo "  ok: $name"
}

unknown "live log unreadable" FAKE_READY=false FAKE_LIVE_RC=1
unknown "live log unreadable on a superseded revision" \
  FAKE_READY=false FAKE_LIVE_RC=1 FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new
unknown "neither log readable" FAKE_READY=false FAKE_LIVE_RC=1 FAKE_PREVIOUS_RC=1
unknown "live log unreadable and container state unreadable" \
  FAKE_READY=false FAKE_LIVE_RC=1 FAKE_RUNNING= FAKE_STARTED_RC=1
reports "the previous log still shows read-only" read_only_volume \
  FAKE_READY=false FAKE_LIVE_RC=1 FAKE_PREVIOUS_LOGS="$ro"
quiet "no previous log" FAKE_READY=false FAKE_PREVIOUS_RC=1
reports "no previous log on a superseded revision" stale_revision \
  FAKE_READY=false FAKE_PREVIOUS_RC=1 FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new
# The kubelet answers for a log it no longer has with a success and this text.
gone='unable to retrieve container logs for containerd://0123abcd'
unknown "live log not retrievable" FAKE_READY=false FAKE_LOGS="$gone" FAKE_PREVIOUS_LOGS=
unknown "live log not retrievable on a superseded revision" \
  FAKE_READY=false FAKE_LOGS="$gone" FAKE_PREVIOUS_LOGS= FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new
reports "only the previous log is not retrievable" stale_revision \
  FAKE_READY=false FAKE_PREVIOUS_LOGS="$gone" FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new
# Any one of the three states shows that the container has started.
unknown "terminated container, log unreadable" \
  FAKE_READY=false FAKE_LIVE_RC=1 FAKE_RUNNING= FAKE_TERMINATED=137
unknown "restarting container, log unreadable" \
  FAKE_READY=false FAKE_LIVE_RC=1 FAKE_RUNNING= FAKE_LAST=137
quiet "container not started" FAKE_READY=false FAKE_RUNNING= FAKE_LIVE_RC=1 FAKE_PREVIOUS_RC=1
reports "container not started on a superseded revision" stale_revision \
  FAKE_READY=false FAKE_RUNNING= FAKE_LIVE_RC=1 FAKE_PREVIOUS_RC=1 FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new

quiet "healthy pod" FAKE_READY=true FAKE_LOGS="$ro"
quiet "healthy pod mid-rollout" FAKE_READY=true FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new
quiet "not ready on the current revision" FAKE_READY=false
quiet "no revisions recorded" FAKE_READY=false FAKE_POD_REV= FAKE_UPDATE_REV=

# A read that failed says nothing, so it is neither an absence nor a finding.
# The failed Job is what raises the alert, and only if later runs fail too.
unread() {
  local name="$1" out; shift
  out="$(WANT_RC=1 run "$@")" || fail "$name: $out"
  [[ "$out" == *'"event":"state_unknown","pod":"server-0"'* ]] || fail "$name: expected state_unknown: $out"
  for other in skipped healthy ignored read_only_volume stale_revision '"kind":"Event"'; do
    [[ "$out" != *"$other"* ]] || fail "$name: must not say $other: $out"
  done
  echo "  ok: $name"
}

says() {
  local name="$1" event="$2" out; shift 2
  out="$(run "$@")"
  [[ "$out" == *"\"event\":\"$event\",\"pod\":\"server-0\""* ]] || fail "$name: expected $event: $out"
  echo "  ok: $name"
}

unread "pod unreadable" FAKE_POD_RC=1
unread "pod unreadable, whatever its log says" FAKE_POD_RC=1 FAKE_LOGS="$ro"
unread "StatefulSet unreadable" FAKE_READY=false FAKE_STS_RC=1
says "server pod absent" skipped FAKE_EXISTS=no
says "healthy pod without a StatefulSet read" healthy FAKE_STS_RC=1

echo "PASS"
