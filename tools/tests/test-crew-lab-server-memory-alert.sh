#!/usr/bin/env bash
# Proves the lab server memory and restart alerts fire on what they watch and
# stay quiet through a healthy run and a replaced pod. The rules are extracted
# from the rendered chart so the cases cannot drift from what ships.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

if ! command -v promtool >/dev/null 2>&1; then
  echo "SKIP: promtool not on PATH; alert rules not verified"
  exit 0
fi

helm template lab "$here/charts/crew-lab" \
  --namespace jdwillmsen-prd \
  -f "$here/charts/crew-lab/values.yaml" \
  | python3 -c "
import sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'PrometheusRule' and doc['metadata']['name'] == 'crew-lab-server-memory':
        print(yaml.safe_dump({'groups': doc['spec']['groups']}, sort_keys=False))
" > "$work/rules.yaml"
[ -s "$work/rules.yaml" ] || fail "could not extract the crew-lab-server-memory rules from the chart"

promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rules"

# A 2 GiB limit, so 75% is 1610612736 bytes.
python3 - "$work/tests.yaml" "$work/rules.yaml" <<'PY'
import sys, yaml
labels = 'namespace="jdwillmsen-prd",pod="lab-minecraft-bedrock-0",container="lab-minecraft-bedrock"'
exp = {'severity': 'warning', 'tenant': 'jdwillmsen', 'namespace': 'jdwillmsen-prd',
       'pod': 'lab-minecraft-bedrock-0', 'container': 'lab-minecraft-bedrock'}
def series(name, values, extra=''):
    return {'series': '%s{%s%s}' % (name, labels, extra), 'values': values}
def memory(values):
    return [series('container_memory_working_set_bytes', values),
            series('kube_pod_container_resource_limits', '2147483648+0x60', ',resource="memory"')]
def case(inputs, at, alert, firing):
    return {'interval': '1m', 'input_series': inputs, 'alert_rule_test': [
        {'eval_time': at, 'alertname': alert,
         'exp_alerts': [{'exp_labels': exp}] if firing else []}]}
high, restart = 'JdwillmsenCrewLabServerMemoryHigh', 'JdwillmsenCrewLabServerRestarted'
tests = [
    case(memory('1300000000+0x60'), '30m', high, False),
    case(memory('1700000000+0x60'), '30m', high, True),
    case(memory('1700000000x5 1300000000x30'), '20m', high, False),
    case([series('kube_pod_container_status_restarts_total', '0x10 1x50')], '15m', restart, True),
    case([series('container_oom_events_total', '0x10 1x50')], '15m', restart, True),
    case([series('kube_pod_container_status_restarts_total', '0x60')], '45m', restart, False),
    # A replaced pod: the old count goes away and the new one starts at zero.
    case([series('kube_pod_container_status_restarts_total', '1x10 stale 0x40')], '45m', restart, False),
]
# promtool compares annotations too; take the ones the chart rendered.
rules = yaml.safe_load(open(sys.argv[2]))['groups'][0]['rules']
annotations = {r['alert']: r['annotations'] for r in rules}
for test in tests:
    for rule in test['alert_rule_test']:
        for alert in rule['exp_alerts']:
            alert['exp_annotations'] = annotations[rule['alertname']]
yaml.safe_dump({'rule_files': ['rules.yaml'], 'evaluation_interval': '1m', 'tests': tests},
               open(sys.argv[1], 'w'), sort_keys=False)
PY

promtool test rules "$work/tests.yaml" || fail "alert rule cases did not hold"
echo "PASS: crew lab server memory alerts"
