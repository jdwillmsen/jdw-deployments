#!/usr/bin/env bash
# Checks that .trivy/ignore.rego removes only what it decided against: the same
# scan with and without it, then charts altered so that a finding must come back.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
image=aquasec/trivy:0.70.0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

if ! command -v docker >/dev/null; then
  [ -z "${CI:-}" ] || fail "docker is required in CI"
  echo "SKIP: docker not found"
  exit 0
fi

mkdir "$work/cache" "$work/tree"
cp -r "$here/charts" "$here/trivy.yaml" "$here/.trivy" "$here/.trivyignore" "$work/tree/"

# scan <name> [extra trivy flags]: one "rule<TAB>message" line per finding
scan() {
  local name="$1"
  shift
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$work/cache:/cache" -v "$work/tree:/repo:ro" -w /repo "$image" \
    fs . --cache-dir /cache --scanners misconfig -f json --quiet "$@" >"$work/$name.json"
  python3 - "$work/$name.json" >"$work/$name" <<'PY'
import json, sys
for r in json.load(open(sys.argv[1])).get("Results", []):
    for m in r.get("Misconfigurations", []):
        print(m["ID"], " ".join(m["Message"].split()), sep="\t")
PY
  LC_ALL=C sort -o "$work/$name" "$work/$name"
}

scan without --ignore-policy ''
scan with

[ -s "$work/with" ] || fail "the scan reported nothing at all"
[ -z "$(LC_ALL=C comm -13 "$work/without" "$work/with")" ] || fail "the policy added a finding"
LC_ALL=C comm -23 "$work/without" "$work/with" >"$work/removed"
for id in KSV-0022 KSV-0105 KSV-0106 KSV-0125; do
  grep -q "^$id" "$work/removed" || fail "$id is no longer removed"
done
if grep -vE '^KSV-(0022|0105|0106|0125)' "$work/removed"; then
  fail "the policy removed a rule it does not name"
fi

template="$work/tree/charts/crew-lab/templates/crew-deployment.yaml"
cp "$template" "$work/template"

# Moving every line down is what re-raised the dismissed alerts.
sed -i '1i{{- /* one */}}\n{{- /* two */}}' "$template"
scan shifted
cmp -s "$work/with" "$work/shifted" || fail "moving the template's lines changed the result"

cp "$work/template" "$template"
sed -i 's/add: \["CHOWN"\]/add: ["CHOWN", "SYS_ADMIN"]/' "$template"
scan capability
grep -q '^KSV-0106' "$work/capability" || fail "an added capability went unreported"

cp "$work/template" "$template"
sed -i 's#image: {{ $.Values.crew.persistence.sharedInit.image }}#image: ghcr.io/somebody-else/tool:1#' "$template"
scan registry
grep -q '^KSV-0125.*share-owner' "$work/registry" || fail "an image from another account went unreported"

echo "PASS: $(wc -l <"$work/removed") of $(wc -l <"$work/without") findings decided against, $(wc -l <"$work/with") still reported"
