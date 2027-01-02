#!/usr/bin/env bash
# The console link warning fires when the link is down or its gauge is gone, and
# stays quiet through the daily restart.
#
# The last block breaks a copy of the rule and expects the same cases to fail,
# so they cannot pass by looking at nothing.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

command -v promtool >/dev/null 2>&1 || { echo "SKIP: promtool not on PATH"; exit 0; }

chart="$here/charts/minecraft-fwb"
helm template jdwillmsen-minecraft-fwb-prd "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-console-bridge.yaml" \
  > "$work/rendered.yaml"
python3 - "$work/rendered.yaml" "$work/rules.yaml" <<'PY' || fail "could not extract the console link rule"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
prom = [d for d in docs if d["kind"] == "PrometheusRule" and d["metadata"]["name"].endswith("-console-bridge")]
assert len(prom) == 1, len(prom)
open(sys.argv[2], "w").write(yaml.safe_dump({"groups": prom[0]["spec"]["groups"]}, sort_keys=False))
PY
promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rule"

series='mc_console_bridge_console_connected{namespace="jdwillmsen-prd",pod="jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0"}'
labels='{severity: warning, namespace: jdwillmsen-prd, tenant: jdwillmsen}'
annotations='
              summary: "FWB world warnings may be deaf: the console link is down"
              description: "For 15 minutes the console link to the server has been down or not reporting, so the paused-saving warning and one world damage warning cannot be trusted. Check the server log for damage. Do not restart FWB for this."
              action: "Check the server log for damage. Do not restart FWB for this; before any restart ask: planned work? Anybody playing?"
              resolved_summary: "The FWB console link is connected again; lines printed while it was down may be missed"
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/alerts.md#fwb-world-warnings-may-be-deaf-the-console-link-is-down"'
fires="
        exp_alerts:
          - exp_labels: $labels
            exp_annotations:$annotations"
cat > "$work/test.yaml" <<YAML
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  - interval: 1m
    name: link down
    input_series:
      - series: '$series'
        values: '1x4 0x40'
    alert_rule_test:
      - eval_time: 19m
        alertname: JdwillmsenMinecraftConsoleLinkDown
      - eval_time: 21m
        alertname: JdwillmsenMinecraftConsoleLinkDown$fires
  - interval: 1m
    name: metric missing from the start
    input_series: []
    alert_rule_test:
      - eval_time: 14m
        alertname: JdwillmsenMinecraftConsoleLinkDown
      - eval_time: 16m
        alertname: JdwillmsenMinecraftConsoleLinkDown$fires
  - interval: 1m
    name: down and then gone is one outage
    input_series:
      - series: '$series'
        values: '1x4 0x8 stale'
    alert_rule_test:
      - eval_time: 21m
        alertname: JdwillmsenMinecraftConsoleLinkDown$fires
  - interval: 1m
    name: the daily restart, 2 minutes down
    input_series:
      - series: '$series'
        values: '1x9 0x1 1x30'
    alert_rule_test:
      - eval_time: 12m
        alertname: JdwillmsenMinecraftConsoleLinkDown
      - eval_time: 30m
        alertname: JdwillmsenMinecraftConsoleLinkDown
  - interval: 1m
    name: a server pod replaced, gauge gone for 10 minutes
    input_series:
      - series: '$series'
        values: '1x9 stale _x9 1x30'
    alert_rule_test:
      - eval_time: 19m
        alertname: JdwillmsenMinecraftConsoleLinkDown
      - eval_time: 30m
        alertname: JdwillmsenMinecraftConsoleLinkDown
YAML
(cd "$work" && promtool test rules test.yaml) || fail "promtool unit tests"

# Two mistakes worth making: paging sooner than a pod replacement takes, and
# asking only whether the gauge reads zero.
cp "$work/rules.yaml" "$work/rules.good"
broken() {
  python3 - "$work/rules.good" "$work/rules.yaml" "$1" <<'PY' || fail "the mistake changed nothing: $2"
import re, sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
rule = doc["groups"][0]["rules"][0]
before = dict(rule)
if sys.argv[3] == "short":
    rule["for"] = "5m"
else:
    rule["expr"] = re.sub(r"absent\((.*) == 1\)", r"\1 == 0", rule["expr"].strip())
assert rule != before
open(sys.argv[2], "w").write(yaml.safe_dump(doc, sort_keys=False, width=4096))
PY
  if (cd "$work" && promtool test rules test.yaml >/dev/null 2>&1); then fail "not caught: $2"; fi
  echo "caught: $2"
}
broken short "a wait shorter than a pod replacement"
broken zero "a rule that cannot see a missing gauge"
echo "PASS: console link alert"
