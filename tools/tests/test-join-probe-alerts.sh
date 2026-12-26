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
              summary: "Minecraft FWB join probe reads joinable but has stopped checking"
              description: "No handshake has completed for more than 3 minutes while mc_joinprobe_joinable still reads 1, so the reading is old and JdwillmsenMinecraftUnjoinable cannot fire. This says nothing about the server. Check the join-probe pod's log; replacing that pod, not the server's, starts the probe again."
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
              summary: "Minecraft FWB cannot be joined"
              description: "The join probe has not completed a session handshake for 10m. Over NetherNet it checks that the signaling endpoint answers and not the gameplay UDP route or a login, so a green probe does not prove a player can join; agent session staleness covers that half. mc_joinprobe_stage says how far it got (0 unreachable, 1 answered the ping, 2 refused the session) and mc_joinprobe_play_status carries the server's own reason when it refused -- 2 means the server is older than the client it was asked about, which is the version skew that locked everyone out in September 2026."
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
              summary: "Minecraft FWB join probe reads joinable but has stopped checking"
              description: "No handshake has completed for more than 3 minutes while mc_joinprobe_joinable still reads 1, so the reading is old and JdwillmsenMinecraftUnjoinable cannot fire. This says nothing about the server. Check the join-probe pod's log; replacing that pod, not the server's, starts the probe again."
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
              summary: "Minecraft FWB join probe is not reporting"
              description: "No mc_joinprobe_joinable series for 15 minutes, so the alert above cannot fire whatever the server is doing. Check the join-probe Deployment and its ServiceMonitor."
EOT

(cd "$work" && promtool test rules tests.yaml) || fail "the join probe alerts do not behave as described"
echo "OK: join probe alerts"
