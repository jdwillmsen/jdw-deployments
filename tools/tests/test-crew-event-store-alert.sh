#!/usr/bin/env bash
# Proves the crew-control event store alerts fire for a database that stays away
# and for a lost event, and stay quiet through a short outage. The rules are
# extracted from the rendered chart so the cases cannot drift from what ships.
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
    if doc and doc.get('kind') == 'PrometheusRule' and doc['metadata']['name'] == 'crew-control-event-store':
        print(yaml.safe_dump({'groups': doc['spec']['groups']}, sort_keys=False))
" > "$work/rules.yaml"
[ -s "$work/rules.yaml" ] || fail "could not extract the crew-control-event-store rules from the chart"

promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rules"

cat > "$work/tests.yaml" <<'YAML'
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  # The database stays away with events waiting for it.
  - interval: 1m
    input_series:
      - {series: 'crew_event_store_degraded{namespace="jdwillmsen-prd"}', values: '1x30'}
      - {series: 'crew_event_store_diverted_events_total{namespace="jdwillmsen-prd"}', values: '3x30'}
      - {series: 'crew_event_store_replayed_events_total{namespace="jdwillmsen-prd"}', values: '0x30'}
      - {series: 'crew_event_store_lost_events_total{namespace="jdwillmsen-prd"}', values: '0x30'}
    alert_rule_test:
      - eval_time: 5m
        alertname: JdwillmsenCrewControlEventStoreDegraded
        exp_alerts: []
      - eval_time: 15m
        alertname: JdwillmsenCrewControlEventStoreDegraded
        exp_alerts:
          - exp_labels:
              severity: warning
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
            exp_annotations:
              summary: "The crew console cannot save its history, and a restart would lose it"
              description: "Only the crew lab is affected: events have been held in memory for 10m and are lost if the console restarts. Do not restart the crew console, or the held history is lost; ask an agent to check the database."
              action: "Do not restart the crew console, or the held history is lost; ask an agent to check the database."
              resolved_summary: "The crew console no longer reports unsaved history; some may have been lost"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-crew-console-cannot-save-its-history-and-a-restart-would-lose-it"
  # A restart with every unit idle: nothing has been written yet, nothing held.
  - interval: 1m
    input_series:
      - {series: 'crew_event_store_degraded{namespace="jdwillmsen-prd"}', values: '1x60'}
      - {series: 'crew_event_store_diverted_events_total{namespace="jdwillmsen-prd"}', values: '0x60'}
      - {series: 'crew_event_store_replayed_events_total{namespace="jdwillmsen-prd"}', values: '0x60'}
      - {series: 'crew_event_store_lost_events_total{namespace="jdwillmsen-prd"}', values: '0x60'}
    alert_rule_test:
      - eval_time: 45m
        alertname: JdwillmsenCrewControlEventStoreDegraded
        exp_alerts: []
  # A database restart: back within minutes, nothing lost, no page.
  - interval: 1m
    input_series:
      - {series: 'crew_event_store_degraded{namespace="jdwillmsen-prd"}', values: '0x5 1x5 0x30'}
      - {series: 'crew_event_store_diverted_events_total{namespace="jdwillmsen-prd"}', values: '0x5 4x35'}
      - {series: 'crew_event_store_replayed_events_total{namespace="jdwillmsen-prd"}', values: '0x11 4x29'}
      - {series: 'crew_event_store_lost_events_total{namespace="jdwillmsen-prd"}', values: '0x40'}
    alert_rule_test:
      - eval_time: 12m
        alertname: JdwillmsenCrewControlEventStoreDegraded
        exp_alerts: []
      - eval_time: 30m
        alertname: JdwillmsenCrewControlEventsLost
        exp_alerts: []
  # One event lost: pages at once, and clears an hour later.
  - interval: 1m
    input_series:
      - {series: 'crew_event_store_lost_events_total{namespace="jdwillmsen-prd"}', values: '0x10 1x100'}
    alert_rule_test:
      - eval_time: 15m
        alertname: JdwillmsenCrewControlEventsLost
        exp_alerts:
          - exp_labels:
              severity: warning
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
            exp_annotations:
              summary: "Part of the crew event history is gone for good"
              description: "Only the crew lab is affected: events were dropped in the last hour and cannot be recovered. In the morning, read the crew console log for the refused or dropped events."
              action: "In the morning, read the crew console log for the refused or dropped events."
              resolved_summary: "No crew events have been lost in the last hour"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#part-of-the-crew-event-history-is-gone-for-good"
      - eval_time: 90m
        alertname: JdwillmsenCrewControlEventsLost
        exp_alerts: []
YAML

promtool test rules "$work/tests.yaml" || fail "alert rule cases did not hold"
echo "PASS: crew-control-event-store alert"
