#!/usr/bin/env bash
# The fwb-seed world's seed is FWB's too, and this repo is public. Fails if it is
# ever written here as a plain value again instead of coming from the secret
# store. Deliberately holds no value and never prints what it finds.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/fwb-seed"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template jdwillmsen-fwb-seed-prd "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" > "$work/seed.yaml"

python3 - "$work/seed.yaml" <<'PY' || fail "the server does not take its seed from the secret store"
import sys, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
pod = next(d for d in docs if d["kind"] == "StatefulSet")["spec"]["template"]["spec"]
server = pod["containers"][0]
seeds = [e for e in server["env"] if e["name"] == "LEVEL_SEED"]
assert len(seeds) == 1, "LEVEL_SEED must be set exactly once"
assert seeds[0] == {"name": "LEVEL_SEED", "value": "$(FWB_SEED_LEVEL_SEED)"}, \
    "LEVEL_SEED is not the reference to the Secret"
es = next(d for d in docs if d["kind"] == "ExternalSecret")
assert [x["secretKey"] for x in es["spec"]["data"]] == ["FWB_SEED_LEVEL_SEED"]
assert es["spec"]["secretStoreRef"] == {"name": "vault", "kind": "ClusterSecretStore"}
# A missing Secret must stop the pod: an optional one would hand the server the
# unexpanded reference as its seed.
assert server["envFrom"] == [{"secretRef": {"name": es["spec"]["target"]["name"]}}]
PY

# A literal assigned to the setting anywhere in the tree, in any of its spellings.
if git -C "$here" grep -q -I -i -E 'level[-_]?seed["'\'']?[[:space:]]*[:=][[:space:]]*["'\'']?-?[0-9]' -- . ':!charts/*/charts'; then
  fail "a seed is written as a plain value; see charts/fwb-seed/README.md"
fi

# Prose and comments too: nothing this chart documents needs a number this long.
if grep -r -q -E '[0-9]{9,}' "$chart"/values*.yaml "$chart/README.md" "$chart/templates"; then
  fail "a long number in charts/fwb-seed looks like a seed"
fi

echo "PASS: fwb-seed takes its seed from the secret store"
