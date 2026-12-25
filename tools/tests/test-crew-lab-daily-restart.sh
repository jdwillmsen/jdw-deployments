#!/usr/bin/env bash
# Runs the daily-restart script as the chart renders it, against a fake kubectl.
# The job is switched on here whatever the values say, so its script stays tested while off.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

render() { helm template lab "$here/charts/crew-lab" -f "$here/charts/crew-lab/values.yaml" "$@"; }

render --set dailyRestart.enabled=true | python3 -c "
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d['kind'] == 'CronJob' and d['metadata']['name'] == 'lab-daily-restart':
        print(d['spec']['jobTemplate']['spec']['template']['spec']['containers'][0]['args'][0])
" > "$work/job.sh"
[ -s "$work/job.sh" ] || fail "the chart renders no daily-restart script"
# Rendered to a file: piped into grep -q, a match kills helm, pipefail turns
# that into "not found", and this check could never fail.
render --set dailyRestart.enabled=false > "$work/off.yaml"
if grep -q daily-restart "$work/off.yaml"; then fail "disabled still renders objects"; fi

echo -n test-ns > "$work/namespace"
sed -i "s|/var/run/secrets/kubernetes.io/serviceaccount/namespace|$work/namespace|; s/SECONDS + 120 /SECONDS + 2 /; s/sleep 3$/sleep 0.2/" "$work/job.sh"
grep -q 'SECONDS + 2 ' "$work/job.sh" || fail "the restart deadline moved, so this test no longer shortens it"

mkdir "$work/bin"
cat > "$work/bin/kubectl" <<'SHIM'
#!/usr/bin/env bash
echo "$*" >> "$WORK/calls"
case "$*" in
  get*) [ "$CASE" = unreadable ] || echo "uid $(cat "$WORK/restarts")" ;;
  *"send-command say"*) [ "$CASE" != mute ] ;;
  *"send-command stop"*)
    [ "$CASE" != undelivered ] || exit 2
    [ "$CASE" = hung ] || echo 5 > "$WORK/restarts" ;;
  *) echo "unexpected: $*" >&2; exit 9 ;;
esac
SHIM
chmod +x "$work/bin/kubectl"

check() { # case, exit code, event
  echo 4 > "$work/restarts"; : > "$work/calls"
  local rc=0 out
  out="$(CASE="$1" WORK="$work" PATH="$work/bin:$PATH" SERVER_POD=lab-minecraft-bedrock-0 \
    SERVER_CONTAINER=lab-minecraft-bedrock NOTICE_SECONDS=0 bash "$work/job.sh" 2>&1)" || rc=$?
  [ "$rc" = "$2" ] || fail "$1: exit $rc, expected $2: $out"
  grep -q "\"event\":\"$3\"" <<<"$out" || fail "$1: no $3 event: $out"
  if grep -q '^delete' "$work/calls"; then fail "$1: deleted something"; fi
  echo "ok: $1"
}
check healthy 0 restarted
check mute 0 restarted
check undelivered 1 failed
check hung 1 failed
check unreadable 1 failed
if grep -q 'send-command stop' "$work/calls"; then fail "unreadable: stopped the server with no baseline"; fi
echo "test-crew-lab-daily-restart: OK"
