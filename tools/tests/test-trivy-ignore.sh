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

# The policy cannot tell which container a root CHOWN finding belongs to, so
# hold the charts to having only the one it was decided for.
chown_only_on_share_owner() {
  local chart values
  for chart in "$work"/tree/charts/*/; do
    for values in "$chart"values*.yaml; do
      helm template "$(basename "$chart")" "$chart" -f "${chart}values.yaml" -f "$values" >"$work/render.yaml" ||
        fail "$(basename "$chart") did not render with $(basename "$values")"
      python3 - "$work/render.yaml" "$(basename "$chart")" <<'PY' || return 1
import sys, yaml

def containers(node):
    if isinstance(node, dict):
        for key in ("containers", "initContainers"):
            yield from node.get(key) or []
        for value in node.values():
            yield from containers(value)
    elif isinstance(node, list):
        for value in node:
            yield from containers(value)

bad = sorted({c["name"] for d in yaml.safe_load_all(open(sys.argv[1])) for c in containers(d)
              if "CHOWN" in (((c.get("securityContext") or {}).get("capabilities") or {}).get("add") or [])
              and (sys.argv[2], c["name"]) != ("crew-lab", "share-owner")})
if bad:
    print(f"{sys.argv[2]}: CHOWN added by {', '.join(bad)}")
    sys.exit(1)
PY
    done
  done
}
chown_only_on_share_owner || fail "a container the policy was not decided for adds CHOWN"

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

mutate quoted "s#$sidecar#image: ghcr.io/somebody-else/tool:1\\n          args:\\n            - |\\n              image: alpine/k8s:1.37.4#"
reported quoted '^KSV-0125.*share-owner' "a quoted trusted image vouched for another"

mutate floating "s#$sidecar#image: alpine/k8s:latest#"
reported floating '^KSV-0125.*share-owner' "a floating third-party tag went unreported"

mutate partial "s#$sidecar#image: itzg/minecraft-bedrock-server:2026#"
reported partial '^KSV-0125.*share-owner' "a partial third-party tag went unreported"

# Trivy cuts a long container short, so a trusted image quoted near the top must
# not stand in for a real one that falls after the cut.
quote='args:\n            - |\n              image: alpine/k8s:1.37.4'
mutate cutoff "s#$sidecar#$quote#; /- name: share-owner\$/,/volumeMounts:/ s#^          resources:\$#          image: somebody/tool:1\\n&#"
reported cutoff '^KSV-0125.*share-owner' "an image past the cut was vouched for by a quoted one"

mutate quotedkey "s#$sidecar#\"image\": somebody/tool:1\\n          $quote#"
reported quotedkey '^KSV-0125.*share-owner' "an image under a quoted key was vouched for"

mutate spacedkey "s#$sidecar#image : somebody/tool:1\\n          $quote#"
reported spacedkey '^KSV-0125.*share-owner' "an image under a spaced key was vouched for"

mutate ownlatest "s#$sidecar#image: ghcr.io/jdwillmsen/tool:latest#"
reported ownlatest '^KSV-0125.*share-owner' "a floating tag on our own image went unreported"

mutate owntagless "s#$sidecar#image: ghcr.io/jdwillmsen/tool#"
reported owntagless '^KSV-0125.*share-owner' "an untagged image of our own went unreported"

cp "$work/template" "$template"
sed -i 's/drop: \["ALL"\]$/&\n              add: ["CHOWN"]/' "$template"
if chown_only_on_share_owner >/dev/null; then
  fail "CHOWN on another container passed the guard"
fi

echo "PASS: $(wc -l <"$work/removed") of $(wc -l <"$work/without") findings decided against, $(wc -l <"$work/with") still reported"
