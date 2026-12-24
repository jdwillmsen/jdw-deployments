#!/usr/bin/env bash
# Renders the crew-lab chart and checks that Prometheus scrapes the lab's units,
# and only those.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/crew-lab"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

render() {
  helm template crew-lab "$chart" --namespace jdwillmsen-prd \
    -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" "$@"
}

check='
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
mons = [d for d in docs if d["kind"] == "PodMonitor"]
if sys.argv[2] == "off":
    assert not mons, [m["metadata"]["name"] for m in mons]
    sys.exit(0)
assert len(mons) == 1, [m["metadata"]["name"] for m in mons]
m = mons[0]
assert m["metadata"]["namespace"] == "jdwillmsen-prd"
assert m["spec"]["namespaceSelector"] == {"matchNames": ["jdwillmsen-prd"]}

units = {d["metadata"]["name"]: d for d in docs
         if d["kind"] == "Deployment" and d["metadata"]["labels"].get("app.kubernetes.io/component") == "crew"}
(expr,) = m["spec"]["selector"]["matchExpressions"]
assert expr["key"] == "app" and expr["operator"] == "In"
scraped = set(expr["values"])

def env(d):
    return {e["name"]: e.get("value") for e in d["spec"]["template"]["spec"]["containers"][0]["env"]}

assert scraped <= set(units), scraped - set(units)
assert "crew-01" in scraped
# Port, not host: the other server sits behind the same gateway address.
lab_port = env(units["crew-01"])["MC_PORT"]
other = {u for u in units if env(units[u])["MC_PORT"] == "31301"}
assert other and set(units) - scraped == other, (set(units) - scraped, other)
assert lab_port != "31301"
for u in scraped:
    d = units[u]
    assert d["spec"]["template"]["metadata"]["labels"]["app"] == u
    ports = d["spec"]["template"]["spec"]["containers"][0]["ports"]
    assert [p["name"] for p in ports] == ["status"], ports

(ep,) = m["spec"]["podMetricsEndpoints"]
assert ep["port"] == "status" and ep["path"] == "/metrics" and ep["interval"] == "60s", ep
assert {"action": "labeldrop", "regex": "pod"} in ep["relabelings"]
assert ep["metricRelabelings"] == [{"sourceLabels": ["__name__"], "regex": "crew_.*", "action": "keep"}]
'
render > "$work/on.yaml"
python3 -c "$check" "$work/on.yaml" on || fail "the lab units are not scraped as expected"
render --set crew.control.metrics.enabled=false > "$work/metrics-off.yaml"
python3 -c "$check" "$work/metrics-off.yaml" off || fail "crew.control.metrics.enabled=false still renders a PodMonitor"
render --set crew.enabled=false > "$work/crew-off.yaml"
python3 -c "$check" "$work/crew-off.yaml" off || fail "crew.enabled=false still renders a PodMonitor"

echo "ok: crew unit metrics"
