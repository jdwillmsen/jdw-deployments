#!/usr/bin/env bash
# Renders the crew-lab chart and checks that its public route stays view-only.
# The task API, /metrics and the probes share each unit's port, so a route that
# reaches any of them hands a public hostname the ability to make crew act.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/crew-lab"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template crew-lab "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" > "$work/rendered.yaml"

python3 - "$work/rendered.yaml" <<'PY' || fail "the crew route is not view-only"
import re, sys, yaml

routes = [d for d in yaml.safe_load_all(open(sys.argv[1]))
          if d and d.get("kind") == "HTTPRoute"]
assert len(routes) == 1, f"want one HTTPRoute, got {len(routes)}"
spec = routes[0]["spec"]
assert spec["hostnames"] == ["crew.prd.jdwlabs.com"], spec["hostnames"]

for rule in spec["rules"]:
    for b in rule.get("backendRefs", []):
        assert b["name"] == "crew-control", f"backend {b['name']} is not crew-control"
    assert not any(f.get("type") == "RequestRedirect" for f in rule.get("filters", [])), "unexpected redirect"

# The gateway anchors a pattern at its start only.
open_ended = [m["path"]["value"] for r in spec["rules"] for m in r.get("matches", [])
              if m["path"]["type"] == "RegularExpression" and not m["path"]["value"].endswith("$")]
assert not open_ended, f"patterns without a closing $ also match longer paths: {open_ended}"

# As the gateway does it: an exact path wins, then the first pattern that fits
# (longest first), then the longest prefix. Only the matches of that one path
# are asked for the method; no other path gets a second chance.
matches = {}
for rule in spec["rules"]:
    if rule.get("backendRefs"):
        for m in rule.get("matches", [{"path": {"type": "PathPrefix", "value": "/"}}]):
            p = m.get("path", {"type": "PathPrefix", "value": "/"})
            assert p["type"] in ("Exact", "PathPrefix", "RegularExpression"), f"unexpected match type {p['type']}"
            matches.setdefault((p["type"], p["value"]), []).append(m.get("method"))

def location(path):
    if ("Exact", path) in matches:
        return "Exact", path
    for v in sorted((v for t, v in matches if t == "RegularExpression"), key=lambda v: (-len(v), v)):
        if re.match(v, path):
            return "RegularExpression", v
    prefixes = [v for t, v in matches if t == "PathPrefix" and (path == v or path.startswith(v.rstrip("/") + "/"))]
    return ("PathPrefix", max(prefixes, key=len)) if prefixes else None

def reachable(path, method="GET"):
    where = location(path)
    return where is not None and any(m in (None, method) for m in matches[where])

for path in ["/", "/camera", "/units/crew-01/camera", "/units/crew-01/v1/state", "/units/crew-01/v1/camera/ws", "/v1/units/stream", "/v1/squads/stream", "/signin", "/auth/login/options", "/auth/methods", "/auth/xbox/start", "/auth/xbox/callback", "/v1/work/crew-01/stop", "/v1/jobs", "/v1/jobs/abc/cancel", "/v1/places", "/v1/heatmap", "/static/console.js", "/v1/insights", "/v1/capacity", "/v1/units/crew-01/explain", "/v1/units/crew-01/inventory/changes", "/v1/events", "/v1/replay/positions", "/v1/alerts", "/v1/alerts/stream", "/v1/alerts/abc/ack", "/v1/alerts/abc/mute", "/v1/explorer/events", "/v1/explorer/tail", "/v1/explorer/views"]:
    assert reachable(path), f"{path} should be routed"
for path in ["/v1/tasks", "/v1/units/crew-01/work", "/v1/units/crew-01/events", "/v1/squads", "/v1/squads/alpha", "/v1/squads/alpha/orders", "/v1/squads/alpha/hello", "/v1/squadsx", "/signinx", "/authx", "/v1/workx", "/v1/jobsx", "/v1/placesx", "/v1/insightsx", "/v1/capacityx", "/v1/capacity/x", "/v1/units/crew-01/explainx", "/v1/units/crew-01/x/explain", "/v1/units//explain", "/v1/units/crew-01/explain/work", "/v1/units/crew-01/inventory/changesx", "/v1/units/crew-01/inventory", "/v1/events/prune", "/v1/eventsx", "/v1/export", "/v1/export/window", "/v1/replay", "/v1/replay/positionsx", "/v1/alertsx", "/v1/alerts/x", "/v1/alerts/abc/delete", "/v1/alerts/abc/ack/x", "/v1/explorerx", "/v1/replay/positions/x", "/v1/units/crew-01/x/inventory/changes", "/v1/heatmapx", "/v1/appearancex", "/v1/appearance/x", "/v1/metrics", "/v1/metrics/queryx", "/v1/metrics/query/x", "/v1/metrics/query_range", "/v1/heatmap/x", "/v1/tasks/abc/cancel", "/metrics", "/metrics/", "/metrics/fleet", "/healthz", "/readyz", "/v1/state", "/v1/camera/ws", "/unitsx", "/v1/unitsx", "/staticx"]:
    assert not reachable(path), f"{path} must not be routed"

for method in ["GET", "POST"]:
    assert reachable("/v1/appearance", method), f"{method} /v1/appearance should be routed"
for method in ["PUT", "PATCH", "DELETE"]:
    assert not reachable("/v1/appearance", method), f"{method} /v1/appearance must not be routed"
for method, paths in {
    "GET": ["/v1/units", "/v1/worlds", "/v1/units/crew-01/lifecycle", "/v1/units/crew-01/drain"],
    "POST": ["/v1/units/crew-01/drain", "/v1/units/crew-01/undrain", "/v1/units/crew-01/retry", "/v1/units/crew-01/offboard/abandon-return", "/v1/alerts/rules/under_attack/mute"],
}.items():
    for path in paths:
        for m in ["GET", "POST", "PUT", "PATCH", "DELETE"]:
            want = m == method or path.endswith("/drain") and m in ("GET", "POST")
            assert reachable(path, m) == want, f"{m} {path}: routed is {not want}, want {want}"
# What a unit says of itself, and what an operator may not do from outside.
for path in ["hello", "phase", "unit-events", "events", "work", "chest/begin", "chest/keep", "chest/end", "offboard", "offboard/x", "offboard/abandon-return/x", "undrain/x", "retry/x", "drain/x", "drainx", "lifecycle/x"]:
    for m in ["GET", "POST"]:
        assert not reachable(f"/v1/units/crew-01/{path}", m), f"{m} /v1/units/{{id}}/{path} must not be routed"
for path in ["/v1/units/", "/v1/units/crew-01", "/v1/units/crew-01/x/drain", "/v1/worldsx", "/v1/worlds/x", "/v1/alerts/rules", "/v1/alerts/rules/x/ack", "/v1/alerts/rules/x/y/mute"]:
    for m in ["GET", "POST"]:
        assert not reachable(path, m), f"{m} {path} must not be routed"
assert reachable("/v1/metrics/query"), "GET /v1/metrics/query should be routed"
for method in ["POST", "PUT", "PATCH", "DELETE"]:
    assert not reachable("/v1/metrics/query", method), f"{method} /v1/metrics/query must not be routed"
PY

# With the route off, nothing public is rendered at all.
helm template crew-lab "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" \
  --set crew.route.enabled=false > "$work/off.yaml"
if grep -q '^kind: HTTPRoute' "$work/off.yaml"; then
  fail "crew.route.enabled=false still renders an HTTPRoute"
fi

echo "PASS: crew route is view-only"
