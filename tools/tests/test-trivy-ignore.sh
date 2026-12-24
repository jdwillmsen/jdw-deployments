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

if grep '^KSV-0022' "$work/removed" | grep -qv "Container 'share-owner' of Deployment 'crew-"; then
  fail "KSV-0022 was removed for another container"
fi

template="$work/tree/charts/crew-lab/templates/crew-deployment.yaml"
cp "$template" "$work/template"

# mutate <name> <sed script>: scan with the crew template altered
mutate() {
  cp "$work/template" "$template"
  sed -i "$2" "$template"
  ! cmp -s "$work/template" "$template" || fail "$1: the alteration matched nothing"
  scan "$1"
}
# reported <name> <pattern> <what went wrong>
reported() {
  grep -qE "$2" "$work/$1" || fail "$3"
}
start_lines() {
  python3 -c 'import json, sys
print(sorted(m["CauseMetadata"].get("StartLine", 0)
             for r in json.load(open(sys.argv[1])).get("Results", [])
             for m in r.get("Misconfigurations", [])))' "$work/$1.json"
}

# Moving rendered lines down is what re-raised the dismissed alerts.
mutate shifted 's/^  namespace: {{ $.Release.Namespace }}$/&\n  annotations:\n    shift: "yes"/'
scan moved --ignore-policy ''
[ "$(start_lines without)" != "$(start_lines moved)" ] || fail "the shift moved no finding"
cmp -s "$work/with" "$work/shifted" || fail "moving rendered lines changed the result"

mutate capability 's/add: \["CHOWN"\]/add: ["CHOWN", "NET_ADMIN"]/'
reported capability '^KSV-0106' "an added capability went unreported"

mutate keeps 's/drop: \["ALL"\]$/drop: ["NET_RAW"]/'
reported keeps '^KSV-0106' "a root container keeping its capabilities went unreported"

mutate writable '/runAsUser: 0/,+2 s/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/'
reported writable '^KSV-0105' "a root container with a writable filesystem went unreported"

mutate other 's/- name: share-owner$/- name: other-init/'
reported other '^KSV-0022.*other-init' "another container's added capability went unreported"

sidecar='image: {{ $.Values.crew.persistence.sharedInit.image }}'
mutate registry "s#$sidecar#image: ghcr.io/somebody-else/tool:1#"
reported registry '^KSV-0125.*share-owner' "an image from another account went unreported"

mutate dockerhub "s#$sidecar#image: somebody/tool:1#"
reported dockerhub '^KSV-0125.*share-owner' "another Docker Hub image went unreported"

mutate quoted "s#$sidecar#image: ghcr.io/somebody-else/tool:1\\n          args:\\n            - |\\n              image: alpine/k8s:1#"
reported quoted '^KSV-0125.*share-owner' "a quoted trusted image vouched for another"

echo "PASS: $(wc -l <"$work/removed") of $(wc -l <"$work/without") findings decided against, $(wc -l <"$work/with") still reported"
