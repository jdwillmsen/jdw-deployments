#!/usr/bin/env bash
# Proves the join probe's alerts fire when they should and stay quiet when they
# should not.
#
# mc_joinprobe_joinable holds its last verdict, so a probe whose loop has
# stopped looks exactly like a server that can be joined. Only the age of
# mc_joinprobe_last_joinable_timestamp_seconds tells them apart, and that age
# is also large whenever the server really is down, which is another alert's
# job. The rules are extracted from the rendered chart rather than copied here,
# so the cases cannot drift away from what ships.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

if ! command -v promtool >/dev/null 2>&1; then
  echo "SKIP: promtool not on PATH; alert rules not verified"
  exit 0
fi

# The production namespace and values, because the rules pin the namespace in
# each expression and read their windows from values.
helm template minecraft-fwb "$here/charts/minecraft-fwb" \
  --namespace jdwillmsen-prd \
  -f "$here/charts/minecraft-fwb/values.yaml" \
  -f "$here/charts/minecraft-fwb/values-prd.yaml" \
  | python3 -c "
import sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'PrometheusRule' and doc['metadata']['name'].endswith('-join-probe'):
        print(yaml.safe_dump({'groups': doc['spec']['groups']}, sort_keys=False))
" > "$work/rules.yaml"
[ -s "$work/rules.yaml" ] || fail "could not extract the join probe rules from the chart"

promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rules"

# promtool's clock starts at unix 0, so a timestamp counting 60 per minute is a
# handshake completed just now, and one that stops counting ages with the clock.
cat > "$work/tests.yaml" <<'EOT'
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  - interval: 1m
    name: a healthy probe raises nothing
    input_series:
      - series: 'mc_joinprobe_joinable{namespace="jdwillmsen-prd"}'
        values: '1+0x60'
      - series: 'mc_joinprobe_last_joinable_timestamp_seconds{namespace="jdwillmsen-prd"}'
        values: '0+60x60'
    alert_rule_test:
      - eval_time: 60m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 60m
        alertname: JdwillmsenMinecraftUnjoinable
        exp_alerts: []

  # The last handshake is at 10m. Its age passes 180s at 14m, and `for` adds 10.
  - interval: 1m
    name: a stuck probe still reading joinable warns
    input_series:
      - series: 'mc_joinprobe_joinable{namespace="jdwillmsen-prd"}'
        values: '1+0x60'
      - series: 'mc_joinprobe_last_joinable_timestamp_seconds{namespace="jdwillmsen-prd"}'
        values: '0+60x10 600+0x50'
    alert_rule_test:
      - eval_time: 23m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 24m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts:
          - exp_labels:
              severity: warning
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
            exp_annotations:
              summary: "The FWB join check is stuck and still says all is well"
              description: "Players may be fine, but no check has succeeded for over 3 minutes while it still reads joinable, so a real outage would not alert. Try to join FWB; if you get in, ask an agent to restart the join checker only, never the game server."
              action: "Try to join FWB; if you get in, ask an agent to restart the join checker only, never the game server."
              resolved_summary: "The FWB join check is no longer reported as stuck"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-fwb-join-check-is-stuck-and-still-says-all-is-well"
      - eval_time: 60m
        alertname: JdwillmsenMinecraftUnjoinable
        exp_alerts: []
      - eval_time: 60m
        alertname: JdwillmsenMinecraftJoinProbeMissing
        exp_alerts: []

  - interval: 1m
    name: a server nobody can join raises only the unjoinable alert
    input_series:
      - series: 'mc_joinprobe_joinable{namespace="jdwillmsen-prd"}'
        values: '1+0x10 0+0x49'
      - series: 'mc_joinprobe_last_joinable_timestamp_seconds{namespace="jdwillmsen-prd"}'
        values: '0+60x10 600+0x49'
    alert_rule_test:
      - eval_time: 30m
        alertname: JdwillmsenMinecraftUnjoinable
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Players cannot join FWB"
              description: "Players are likely locked out: the join check has failed more often than it worked over the last 10m. Check that no planned work is running, then try to join FWB and open the runbook, deleting and restarting nothing."
              action: "Check that no planned work is running, then try to join FWB and open the runbook, deleting and restarting nothing."
              resolved_summary: "The FWB join alert has ended; try joining to be sure"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#players-cannot-join-fwb"
      - eval_time: 30m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 60m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []

  # 16:40 UTC: a countdown, then the server is away for a probe or two. The
  # second restart is far slower than any seen, to leave room.
  - interval: 1m
    name: the nightly restart raises nothing
    input_series:
      - series: 'mc_joinprobe_joinable{namespace="jdwillmsen-prd"}'
        values: '1+0x9 0 0 1+0x20 0+0x4 1+0x20'
      - series: 'mc_joinprobe_last_joinable_timestamp_seconds{namespace="jdwillmsen-prd"}'
        values: '0+60x9 540 540 720+60x20 1920+0x4 2280+60x20'
    alert_rule_test:
      - eval_time: 12m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 24m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 38m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 38m
        alertname: JdwillmsenMinecraftUnjoinable
        exp_alerts: []
      - eval_time: 50m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []

  # The gauge can read 1 beside an old timestamp for a scrape that lands between
  # the two being set on recovery. `for` is what keeps that quiet.
  - interval: 1m
    name: an old timestamp for a few minutes raises nothing
    input_series:
      - series: 'mc_joinprobe_joinable{namespace="jdwillmsen-prd"}'
        values: '1+0x40'
      - series: 'mc_joinprobe_last_joinable_timestamp_seconds{namespace="jdwillmsen-prd"}'
        values: '0+60x10 600+0x11 1320+60x18'
    alert_rule_test:
      - eval_time: 22m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 40m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []

  # A new pod is a new series: it starts at 0/0 until its first probe, and it
  # inherits neither the old pod's age nor its pending `for`.
  - interval: 1m
    name: replacing a stuck probe pod clears the warning and raises no new one
    input_series:
      - series: 'mc_joinprobe_joinable{namespace="jdwillmsen-prd",pod="old"}'
        values: '1+0x30 stale'
      - series: 'mc_joinprobe_last_joinable_timestamp_seconds{namespace="jdwillmsen-prd",pod="old"}'
        values: '0+60x10 600+0x20 stale'
      - series: 'mc_joinprobe_joinable{namespace="jdwillmsen-prd",pod="new"}'
        values: '_x31 0 1+0x30'
      - series: 'mc_joinprobe_last_joinable_timestamp_seconds{namespace="jdwillmsen-prd",pod="new"}'
        values: '_x31 0 1920+60x30'
    alert_rule_test:
      - eval_time: 30m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts:
          - exp_labels:
              severity: warning
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              pod: old
            exp_annotations:
              summary: "The FWB join check is stuck and still says all is well"
              description: "Players may be fine, but no check has succeeded for over 3 minutes while it still reads joinable, so a real outage would not alert. Try to join FWB; if you get in, ask an agent to restart the join checker only, never the game server."
              action: "Try to join FWB; if you get in, ask an agent to restart the join checker only, never the game server."
              resolved_summary: "The FWB join check is no longer reported as stuck"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-fwb-join-check-is-stuck-and-still-says-all-is-well"
      - eval_time: 32m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 45m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 45m
        alertname: JdwillmsenMinecraftJoinProbeMissing
        exp_alerts: []

  - interval: 1m
    name: no series at all is left to the absent alert
    input_series: []
    alert_rule_test:
      - eval_time: 30m
        alertname: JdwillmsenMinecraftJoinProbeStale
        exp_alerts: []
      - eval_time: 30m
        alertname: JdwillmsenMinecraftJoinProbeMissing
        exp_alerts:
          - exp_labels:
              severity: warning
              tenant: jdwillmsen
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "The FWB join check has stopped reporting"
              description: "Players may be fine, but for 15 minutes nothing has been checking whether they can join. Try to join FWB, then check that the join checker is running."
              action: "Try to join FWB, then check that the join checker is running."
              resolved_summary: "The FWB join check is reporting again"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-fwb-join-check-has-stopped-reporting"
EOT

(cd "$work" && promtool test rules tests.yaml) || fail "the join probe alerts do not behave as described"
echo "OK: join probe alerts"
