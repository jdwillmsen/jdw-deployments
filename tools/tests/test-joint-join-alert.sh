#!/usr/bin/env bash
# Proves that "Players cannot join FWB" is one alert from the first of its three
# signals to the last. The times are those of 2027-01-01.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

if ! command -v promtool >/dev/null 2>&1; then
  [ -z "${CI:-}" ] || fail "promtool not on PATH"
  echo "SKIP: promtool not on PATH; the joint alert was not verified"
  exit 0
fi

helm template minecraft-fwb "$here/charts/minecraft-fwb" --namespace jdwillmsen-prd \
  -f "$here/charts/minecraft-fwb/values.yaml" -f "$here/charts/minecraft-fwb/values-prd.yaml" \
  | python3 -c "
import sys, yaml
names = {}
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'PrometheusRule':
        for g in doc['spec']['groups']:
            for r in g['rules']:
                names.setdefault(r.get('alert'), r)
        if doc['metadata']['name'].endswith('-join-probe-joint'):
            print(yaml.safe_dump({'groups': doc['spec']['groups']}, sort_keys=False))
joint = names.get('JdwillmsenMinecraftPlayersCannotJoin')
assert joint, 'no joint alert'
assert not joint.get('for'), 'the joint alert waits on top of its signals'
# The third signal lives in the platform repository and cannot be seen here.
for want in ('Unjoinable', 'Unreachable'):
    assert 'JdwillmsenMinecraft' + want in names, want + ' is read but no longer defined'
" > "$work/rules.yaml" || fail "the joint alert is not rendered as expected"
[ -s "$work/rules.yaml" ] || fail "could not extract the joint rule from the chart"

# Minute 0 is 01:30. At each step the alert is either there exactly once or not
# at all; its labels never change, so Alertmanager sees one alert throughout.
python3 - "$work" <<'PY'
import sys, yaml
work = sys.argv[1]
rule = yaml.safe_load(open(f"{work}/rules.yaml"))["groups"][0]["rules"][0]
firing = [{"exp_labels": rule["labels"], "exp_annotations": rule["annotations"]}]

def signal(name, start, end, state="firing", **labels):
    extra = "".join(f', {k}="{v}"' for k, v in labels.items())
    return {"series": f'ALERTS{{alertname="JdwillmsenMinecraft{name}", alertstate="{state}", severity="critical"{extra}}}',
            "values": " ".join("1" if start <= m <= end else "stale" if m == end + 1 else "_" for m in range(31))}

def case(name, signals, first, last):
    return {"name": name, "interval": "1m", "input_series": signals, "alert_rule_test": [
        {"eval_time": f"{m}m", "alertname": rule["alert"], "exp_alerts": firing if first <= m <= last else []}
        for m in range(31)]}

none = (1, 0)
yaml.safe_dump({"rule_files": ["rules.yaml"], "evaluation_interval": "1m", "tests": [
    case("1 January: no gap while one signal hands over to the other", [
        signal("Unreachable", 5, 9, job="probe/fwb", instance="http://server"),
        signal("Unjoinable", 7, 15, pod="join-probe-a"),
        signal("ServerUnreachable", 10, 10, state="pending", pod="server-0")], 5, 15),
    case("the server check alone is enough", [signal("ServerUnreachable", 4, 8, pod="server-0")], 4, 8),
    case("the join check alone is enough", [signal("Unjoinable", 4, 8, pod="join-probe-a")], 4, 8),
    case("a waiting signal is not one yet", [signal("Unjoinable", 4, 20, state="pending", pod="join-probe-a")], *none),
    case("another alert does not count", [signal("TickRateDegraded", 4, 20)], *none),
]}, open(f"{work}/tests.yaml", "w"), sort_keys=False)
PY

( cd "$work" && promtool test rules tests.yaml ) || fail "joint alert tests did not pass"
echo "PASS: one alert from the first signal to the last, and none without them"
