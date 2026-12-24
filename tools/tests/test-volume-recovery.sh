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
    [[ "${FAKE_EXISTS:-yes}" == "no" ]] && exit 1
    # A sidecar is listed first and is always ready, so a read by position sees
    # it and not the server.
    if [[ "$*" == *containerStatuses* ]]; then
      if [[ "$*" == *"containerStatuses[0]"* ]]; then printf 'true'
      elif [[ "$*" == *"[?(@.name=='server')].ready"* ]]; then printf '%s' "${FAKE_READY:-true}"
      fi
      exit 0
    fi
    [[ "$*" == *updateRevision* ]] && { printf '%s' "${FAKE_UPDATE_REV-rev-current}"; exit 0; }
    [[ "$*" == *controller-revision-hash* ]] && { printf '%s' "${FAKE_POD_REV-rev-current}"; exit 0; }
    exit 0 ;;
  logs)
    # Logs without the server named are a sidecar's, which say nothing of it.
    [[ "$*" == *"-c server "* ]] && printf '%s\n' "${FAKE_LOGS:-}"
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
  [ "$rc" -eq 0 ] || fail "the job exited $rc: $out"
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

quiet "healthy pod" FAKE_READY=true FAKE_LOGS="$ro"
quiet "healthy pod mid-rollout" FAKE_READY=true FAKE_POD_REV=rev-old FAKE_UPDATE_REV=rev-new
quiet "not ready on the current revision" FAKE_READY=false
quiet "revisions unreadable" FAKE_READY=false FAKE_POD_REV= FAKE_UPDATE_REV=
quiet "server pod absent" FAKE_EXISTS=no

echo "PASS"
