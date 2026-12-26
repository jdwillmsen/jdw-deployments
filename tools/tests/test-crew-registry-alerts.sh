#!/usr/bin/env bash
# Proves the crew-control registry alerts fire for a refused registry or an
# unread history that lasts, and stay quiet for one that clears. The rule is extracted from the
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
    if doc and doc.get('kind') == 'PrometheusRule' and doc['metadata']['name'] == 'crew-control-registry':
        print(yaml.safe_dump({'groups': doc['spec']['groups']}, sort_keys=False))
" > "$work/rules.yaml"
[ -s "$work/rules.yaml" ] || fail "could not extract the crew-control-registry rule from the chart"

promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rules"

cat > "$work/tests.yaml" <<'YAML'
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
      - {series: 'crew_registry_valid{namespace="jdwillmsen-prd"}', values: '0x30'}
    alert_rule_test:
      - eval_time: 3m
        alertname: JdwillmsenCrewControlRegistryInvalid
        exp_alerts: []
      - eval_time: 10m
        alertname: JdwillmsenCrewControlRegistryInvalid
        exp_alerts:
          - exp_labels:
              severity: warning
              tenant: jdwillmsen
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: crew-control is refusing the unit registry
              description: >-
                The declared unit list has been refused, wholly or for some units, for
                5m, so what runs is not what is declared.
                Read the crew-control log for `registry_invalid`, which names the fault.
                Fix the registry file; it recovers without a restart. Remove at most 3 units at a time.
  # Back within the window: no page.
  - interval: 1m
    input_series:
      - {series: 'crew_registry_valid{namespace="jdwillmsen-prd"}', values: '0x3 1x30'}
    alert_rule_test:
      - eval_time: 10m
        alertname: JdwillmsenCrewControlRegistryInvalid
        exp_alerts: []
  - interval: 1m
    input_series:
      - {series: 'crew_registry_history_read{namespace="jdwillmsen-prd"}', values: '0x30'}
    alert_rule_test:
      - eval_time: 3m
        alertname: JdwillmsenCrewControlHistoryUnread
        exp_alerts: []
      - eval_time: 10m
        alertname: JdwillmsenCrewControlHistoryUnread
        exp_alerts:
          - exp_labels:
              severity: warning
              tenant: jdwillmsen
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: crew-control has not read its unit history
              description: >-
                The lifecycle history has been unread for 5m,
                so no unit is retired, no removed unit's work is failed and hellos are refused.
                Read the crew-control log for `lifecycle_waiting`; the database is the likely cause.
  # Back within the window: no page.
  - interval: 1m
    input_series:
      - {series: 'crew_registry_history_read{namespace="jdwillmsen-prd"}', values: '0x3 1x30'}
    alert_rule_test:
      - eval_time: 10m
        alertname: JdwillmsenCrewControlHistoryUnread
        exp_alerts: []
YAML

promtool test rules "$work/tests.yaml" || fail "alert rule cases did not hold"
echo "PASS: crew-control-registry alerts"
