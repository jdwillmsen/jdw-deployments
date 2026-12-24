#!/usr/bin/env bash
# Renders crew-lab with exactly the value files Argo CD runs it with and fails if
# the roster is larger than crew-control accepts. The other crew suites name
# their own value files, so none of them sees the roster that is deployed.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

mapfile -t files < <(python3 -c '
import sys, yaml
app = next(a for a in yaml.safe_load(open(sys.argv[1]))["apps"] if a["name"] == "crew-lab-prd")
print(app["chartPath"], *app["valueFiles"], sep="\n")' "$here/argocd/prd/config.yaml")
[ "${#files[@]}" -gt 1 ] || fail "argocd/prd/config.yaml lists no value files for crew-lab-prd"
chart="$here/${files[0]}"
args=()
for file in "${files[@]:1}"; do args+=(-f "$chart/$file"); done
helm template crew-lab "$chart" --namespace jdwillmsen-prd "${args[@]}" > "$work/rendered.yaml"

python3 - "$work/rendered.yaml" <<'PY' || fail "the deployed crew roster does not fit crew-control"
import json, sys, yaml

# maxUnits in crew-control's internal/roster: it refuses to start above it.
CAP = 26

dep = next(d for d in yaml.safe_load_all(open(sys.argv[1]))
           if d and d["kind"] == "Deployment" and d["metadata"]["name"] == "crew-control")
env = {e["name"]: e.get("value") for e in dep["spec"]["template"]["spec"]["containers"][0]["env"]}
units = json.loads(env["CREW_UNITS"])
assert units, "the rendered roster is empty, so nothing was checked"
assert len(units) <= CAP, f"{len(units)} units, crew-control takes at most {CAP}: {[u['id'] for u in units]}"
print(f"ok: {len(units)} of {CAP} units")
PY
