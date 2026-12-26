#!/usr/bin/env bash
# Every alert in the FWB chart below critical carries `tenant: jdwillmsen`.
#
# Alertmanager sends a warning straight to Discord only with that label; without
# it the warning reaches the AI-SRE relay and nobody else, which looks the same
# as an alert that never fired. Critical alerts reach Discord either way.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/minecraft-fwb"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

# Production's values with the browser checks switched on, so that rules which
# are off today are read before they are ever switched on. The digest is made
# up: this renders the chart and pulls nothing.
helm template minecraft-fwb "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" \
  -f "$chart/values-console-bridge.yaml" -f "$chart/values-map-pack.yaml" \
  --set map.checks.secret.create=true --set map.checks.enabled=true \
  --set map.checks.networkPolicyEnforced=true --set map.checks.image.tag=1.0.0 \
  --set "map.checks.image.digest=sha256:$(printf 'a%.0s' $(seq 64))" \
  > "$work/chart.yaml"

python3 - "$work/chart.yaml" "$chart/templates" <<'PY' || fail "an alert would not reach Discord, or was not checked"
import pathlib, re, sys, yaml

rules = []
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if not doc:
        continue
    if doc["kind"] == "PrometheusRule":
        groups = doc["spec"]["groups"]
    elif doc["kind"] == "ConfigMap" and "loki_rule" in (doc["metadata"].get("labels") or {}):
        groups = [g for text in doc["data"].values() for g in yaml.safe_load(text)["groups"]]
    else:
        continue
    rules += [r for g in groups for r in g["rules"] if "alert" in r]

# A rule behind a switch this render leaves off would pass by not being read.
written = {name for f in pathlib.Path(sys.argv[2]).iterdir()
           for name in re.findall(r"^\s*- alert:\s*(\S+)", f.read_text(), re.M)}
unread = written - {r["alert"] for r in rules}
assert not unread, f"written in the chart but not rendered here: {sorted(unread)}"

untagged = sorted({r["alert"] for r in rules
                   if r.get("labels", {}).get("severity") != "critical"
                   and r.get("labels", {}).get("tenant") != "jdwillmsen"})
assert not untagged, f"below critical and without tenant: jdwillmsen: {untagged}"
print(f"OK: {len(rules)} rules, every one below critical carries the tenant")
PY
