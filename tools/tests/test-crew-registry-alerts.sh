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
              summary: "The crew console is refusing the new bot list"
              description: "Only the crew lab is affected: all or part of the list has been refused for 5m. Read the crew console log for registry_invalid, then have the bot list file fixed."
              action: "Read the crew console log for registry_invalid, then have the bot list file fixed."
              resolved_summary: "The crew console no longer reports the bot list as refused"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-crew-console-is-refusing-the-new-bot-list"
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
              summary: "The crew console is turning bots away because it cannot read their history"
              description: "Only the crew lab is affected: the history has been unread for 5m. Check the database, then read the crew console log for lifecycle_waiting."
              action: "Check the database, then read the crew console log for lifecycle_waiting."
              resolved_summary: "The crew console no longer reports its history as unread"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-crew-console-is-turning-bots-away-because-it-cannot-read-their-history"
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
