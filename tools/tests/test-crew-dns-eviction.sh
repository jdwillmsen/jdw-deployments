#!/usr/bin/env bash
# Renders the crew-lab chart and checks that each lab unit can have its own pod
# replaced when its network never worked, and that nothing else can.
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
render > "$work/on.yaml"
render --set crew.dnsEviction.enabled=false > "$work/off.yaml"

python3 - "$work/on.yaml" "$work/off.yaml" <<'PY' || fail "the DNS eviction render is wrong"
import sys, yaml

def units(path):
    for d in yaml.safe_load_all(open(path)):
        if d and d["kind"] == "Deployment":
            pod = d["spec"]["template"]["spec"]
            for c in pod["containers"]:
                if c["name"] == "crew":
                    yield d["metadata"]["name"], pod, c

lab = other = 0
for name, pod, c in units(sys.argv[1]):
    env = {e["name"]: e.get("value") for e in c["env"]}
    volumes = {v["name"]: v for v in pod["volumes"]}
    mounts = [m["name"] for m in c["volumeMounts"] if m.get("mountPath") == "/evict"]
    if "DNS_EVICT_DIR" not in env:
        assert not mounts and "dns-evict" not in volumes, name
        other += 1
        continue
    lab += 1
    assert env["DNS_EVICT_DIR"] == "/evict" and mounts == ["dns-evict"], name
    assert volumes["dns-evict"]["emptyDir"] == {"sizeLimit": "1Mi"}, name
    # The record must be on the unit's own volume, under a name of its own.
    assert env["DNS_EVICT_RECORD"] == f"/data/dns-eviction-{name}", name
    assert any(m["name"] == "data" and m["mountPath"] == "/data" for m in c["volumeMounts"]), name
    p = c["startupProbe"]
    assert p["periodSeconds"] * p["failureThreshold"] > 300, f"{name}: restarted before the unit can evict"
    assert not env["MC_HOST"].startswith("fwb"), name
assert lab > 0, "no lab unit has DNS eviction"

for name, pod, c in units(sys.argv[2]):
    assert not any(e["name"].startswith("DNS_EVICT") for e in c["env"]), name
    assert "dns-evict" not in {v["name"] for v in pod["volumes"]}, name
print(f"{lab} units with eviction, {other} without")
PY

echo "PASS: lab units replace a pod that never resolved a name"
