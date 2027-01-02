#!/usr/bin/env bash
# The world-volume rate alert fires on growth like the 2026-11-22 incident (2 GiB
# in 100 minutes) and stays quiet on a flat claim, on the size of churn the nightly
# backup and map snapshots cause, and on another claim in the namespace.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

command -v promtool >/dev/null 2>&1 || { echo "SKIP: promtool not on PATH"; exit 0; }

chart="$here/charts/minecraft-fwb"
helm template jdwillmsen-minecraft-fwb-prd "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" > "$work/rendered.yaml"
python3 - "$work/rendered.yaml" "$work/rules.yaml" <<'PY' || fail "could not extract the world-volume rule"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
prom = [d for d in docs if d["kind"] == "PrometheusRule" and d["metadata"]["name"].endswith("-world-volume")]
assert len(prom) == 1, len(prom)
open(sys.argv[2], "w").write(yaml.safe_dump({"groups": prom[0]["spec"]["groups"]}, sort_keys=False))
PY
promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rule"

pvc='datadir-jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0'
sel() { echo "kubelet_volume_stats_available_bytes{namespace=\"jdwillmsen-prd\",persistentvolumeclaim=\"$1\"}"; }
# Free space in bytes, one sample per minute. 1 GiB = 1073741824.
cat > "$work/test.yaml" <<YAML
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  # The incident: 2 GiB free falling about 20 MiB a minute (2 GiB in 100 min).
  - interval: 1m
    input_series:
      - series: '$(sel "$pvc")'
        values: '2147483648-20971520x90'
    alert_rule_test:
      - eval_time: 3m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
      - eval_time: 8m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
        exp_alerts:
          - exp_labels: {severity: critical, namespace: jdwillmsen-prd}
            exp_annotations:
              summary: "The FWB disk is filling fast and the server will stop"
              description: "The world disk is full within 2 hours at this rate. Ask: planned work? Anybody playing? Pause the restart jobs, find what is writing (du in the runbook) and stop that writer, not FWB. Delete no world files; enlarge the disk only for real data. Switch them on again once the disk has room."
              action: "Ask: planned work? Anybody playing? Pause the restart jobs, find what is writing (du in the runbook) and stop that writer, not FWB. Delete no world files; enlarge the disk only for real data. Switch them on again once the disk has room."
              resolved_summary: "The FWB disk is no longer filling fast; it may still be nearly full"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-fwb-disk-is-filling-fast-and-the-server-will-stop"
      - eval_time: 40m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
        exp_alerts:
          - exp_labels: {severity: critical, namespace: jdwillmsen-prd}
            exp_annotations:
              summary: "The FWB disk is filling fast and the server will stop"
              description: "The world disk is full within 2 hours at this rate. Ask: planned work? Anybody playing? Pause the restart jobs, find what is writing (du in the runbook) and stop that writer, not FWB. Delete no world files; enlarge the disk only for real data. Switch them on again once the disk has room."
              action: "Ask: planned work? Anybody playing? Pause the restart jobs, find what is writing (du in the runbook) and stop that writer, not FWB. Delete no world files; enlarge the disk only for real data. Switch them on again once the disk has room."
              resolved_summary: "The FWB disk is no longer filling fast; it may still be nearly full"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-fwb-disk-is-filling-fast-and-the-server-will-stop"
  # A claim that fills and stays full keeps the page up, not a "resolved".
  - interval: 1m
    input_series:
      - series: '$(sel "$pvc")'
        values: '2147483648-20971520x90 0+0x90'
    alert_rule_test:
      - eval_time: 150m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
        exp_alerts:
          - exp_labels: {severity: critical, namespace: jdwillmsen-prd}
            exp_annotations:
              summary: "The FWB disk is filling fast and the server will stop"
              description: "The world disk is full within 2 hours at this rate. Ask: planned work? Anybody playing? Pause the restart jobs, find what is writing (du in the runbook) and stop that writer, not FWB. Delete no world files; enlarge the disk only for real data. Switch them on again once the disk has room."
              action: "Ask: planned work? Anybody playing? Pause the restart jobs, find what is writing (du in the runbook) and stop that writer, not FWB. Delete no world files; enlarge the disk only for real data. Switch them on again once the disk has room."
              resolved_summary: "The FWB disk is no longer filling fast; it may still be nearly full"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#the-fwb-disk-is-filling-fast-and-the-server-will-stop"
  # A flat claim.
  - interval: 1m
    input_series:
      - series: '$(sel "$pvc")'
        values: '4294967296+0x180'
    alert_rule_test:
      - eval_time: 120m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
  # Real churn: 25 MiB lost over half an hour (about the largest seen in 15 days), then freed.
  - interval: 1m
    input_series:
      - series: '$(sel "$pvc")'
        values: '4294967296-873813x30 4268752906+873813x30 4294967296+0x120'
    alert_rule_test:
      - eval_time: 30m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
      - eval_time: 120m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
  # A different claim in the namespace growing as fast must not raise it.
  - interval: 1m
    input_series:
      - series: '$(sel "datadir-something-else-0")'
        values: '2147483648-20971520x90'
    alert_rule_test:
      - eval_time: 60m
        alertname: JdwillmsenMinecraftWorldVolumeFillingFast
YAML
(cd "$work" && promtool test rules test.yaml) || fail "promtool unit tests"
echo "PASS: world volume alert"
