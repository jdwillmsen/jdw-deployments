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
              summary: crew-control event history is held in memory only
              description: >-
                crew-control has held events in memory, unwritten to Postgres, for
                10m. They are lost if it restarts, so fix
                the database first and do not restart it. Read its log for
                `event_store_degraded`.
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
              summary: crew-control lost event history
              description: >-
                Events were dropped in the last hour and will not reach Postgres: the
                memory store filled up, or the database refused one. A refused one is
                logged as `event_replay_rejected`.
      - eval_time: 90m
        alertname: JdwillmsenCrewControlEventsLost
        exp_alerts: []
YAML

promtool test rules "$work/tests.yaml" || fail "alert rule cases did not hold"
echo "PASS: crew-control-event-store alert"
