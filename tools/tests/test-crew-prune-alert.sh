#!/usr/bin/env bash
# Proves the crew-control prune alert fires for a prune that keeps failing and
# stays quiet when the hourly retry succeeds. The rule is extracted from the
# rendered chart so the cases cannot drift from what ships.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

if ! command -v promtool >/dev/null 2>&1; then
  echo "SKIP: promtool not on PATH; alert rules not verified"
  exit 0
fi

helm template crew-lab "$here/charts/crew-lab" \
  --namespace jdwillmsen-prd \
  -f "$here/charts/crew-lab/values.yaml" \
  | python3 -c "
import sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'PrometheusRule' and doc['metadata']['name'] == 'crew-control-prune':
        print(yaml.safe_dump({'groups': doc['spec']['groups']}, sort_keys=False))
" > "$work/rules.yaml"
[ -s "$work/rules.yaml" ] || fail "could not extract the crew-control-prune rule from the chart"

promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rules"

cat > "$work/tests.yaml" <<'YAML'
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  # The event prune fails and the hourly retry fails too: 0 for the whole run.
  - interval: 1m
    input_series:
      - {series: 'crew_prune_last_run_ok{namespace="jdwillmsen-prd",table="event"}', values: '0x200'}
      - {series: 'crew_prune_last_run_ok{namespace="jdwillmsen-prd",table="position"}', values: '1x200'}
    alert_rule_test:
      - eval_time: 90m
        alertname: JdwillmsenCrewControlPruneFailing
        exp_alerts: []
      - eval_time: 130m
        alertname: JdwillmsenCrewControlPruneFailing
        exp_alerts:
          - exp_labels:
              severity: warning
              tenant: jdwillmsen
              namespace: jdwillmsen-prd
              table: event
            exp_annotations:
              summary: "The crew console is not clearing out its old records"
              description: "Only the crew lab database is affected: the event cleanup has kept failing for 2h. In the morning, read the crew console log to see which cleanup failed."
              action: "In the morning, read the crew console log to see which cleanup failed."
              resolved_summary: "The crew console no longer reports a failing cleanup"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-crew-console-is-not-clearing-out-its-old-records"
  # One failed pass, cleared by the retry an hour later: no page.
  - interval: 1m
    input_series:
      - {series: 'crew_prune_last_run_ok{namespace="jdwillmsen-prd",table="event"}', values: '0x60 1x200'}
    alert_rule_test:
      - eval_time: 130m
        alertname: JdwillmsenCrewControlPruneFailing
        exp_alerts: []
YAML

promtool test rules "$work/tests.yaml" || fail "alert rule cases did not hold"
echo "PASS: crew-control-prune alert"
