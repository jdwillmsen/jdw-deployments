#!/usr/bin/env bash
# Renders crew-lab with exactly the value files Argo CD runs it with and fails if
# the unit registry is larger than crew-control accepts. The other crew suites
# name their own value files, so none of them sees what is deployed.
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

python3 - "$work/rendered.yaml" <<'PY' || fail "the deployed crew registry does not fit crew-control"
import sys, yaml

# maxUnits in crew-control's internal/roster: above it the whole registry file is
# refused.
CAP = 26

cm = next(d for d in yaml.safe_load_all(open(sys.argv[1]))
          if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "crew-registry")
# The registry rather than CREW_UNITS, which leaves stopped units out.
units = yaml.safe_load(cm["data"]["registry.yaml"])["units"]
assert units, "the rendered registry is empty, so nothing was checked"
assert len(units) <= CAP, (
    f"{len(units)} units declared, crew-control takes at most {CAP}. A unit with replicas: 0 still "
    "counts: take one out of crew.units (crew-control then fails its unfinished work), "
    "or raise maxUnits in crew-control first.")
print(f"ok: {len(units)} of {CAP} units")
PY
