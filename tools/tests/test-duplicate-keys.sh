#!/usr/bin/env bash
# No rendered chart may repeat a YAML key: Trivy reports nothing at all for a
# file that does, so the repeat hides every finding in it.
#
# Each app is rendered the way Argo renders it: its own values files, release
# name and namespace, from argocd/*/config.yaml.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
export PATH="$HOME/.local/bin:$PATH"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }
check() { python3 "$here/tools/check-duplicate-keys" < "$1"; }

# render <root> <app name> <namespace> <chart path> <values files...>
render() {
  local root="$1" name="$2" ns="$3" chart="$4" vf
  shift 4
  local -a values=()
  for vf in "$@"; do values+=(-f "$root/$chart/$vf"); done
  helm template "jdwillmsen-$name" "$root/$chart" --namespace "$ns" --include-crds "${values[@]}"
}

: > "$work/covered"
for config in "$here"/argocd/*/config.yaml; do
  apps="$(yq '.apps | length' "$config")"
  [ "$apps" -gt 0 ] || fail "$config lists no apps"
  for i in $(seq 0 $((apps - 1))); do
    name="$(yq ".apps[$i].name" "$config")"
    ns="$(yq ".apps[$i].namespace" "$config")"
    chart="$(yq ".apps[$i].chartPath" "$config")"
    mapfile -t values < <(yq ".apps[$i].valueFiles[]" "$config")
    render "$here" "$name" "$ns" "$chart" "${values[@]}" > "$work/$name.yaml" || fail "$name does not render"
    check "$work/$name.yaml" || fail "$name has a duplicate key"
    echo "$chart" >> "$work/covered"
    echo "ok: $name"
  done
done

for dir in "$here"/charts/*/; do
  chart="charts/$(basename "$dir")"
  grep -qx "$chart" "$work/covered" || fail "$chart has no app in argocd/, so its production values were not checked"
done

# A second image key on a container, added to a real template, must be caught.
cp -r "$here/charts" "$work/charts"
target="$work/charts/minecraft-fwb/templates/recovery-cronjob.yaml"
sed -i '0,/^\( *\)image: .*/s//&\n\1image: example.invalid\/second:1/' "$target"
grep -q 'example.invalid/second:1' "$target" || fail "could not add a second image key"
render "$work" minecraft-fwb-prd jdwillmsen-prd charts/minecraft-fwb \
  values.yaml values-prd.yaml > "$work/second-image.yaml" || fail "the altered chart does not render"
if check "$work/second-image.yaml" > "$work/out"; then fail "a second image key passed"; fi
grep -q "duplicate key 'image'" "$work/out" || fail "failed for another reason: $(cat "$work/out")"
echo "ok: a second image key is rejected"

printf 'a: {k: 1, "k": 2}\n' > "$work/quoted.yaml"
if check "$work/quoted.yaml" >/dev/null; then fail "a quoted repeat of a key passed"; fi
printf 'x: &x {k: 1}\nz:\n  <<: *x\n  k: 2\n' > "$work/merge.yaml"
check "$work/merge.yaml" || fail "a merge key override was rejected"
printf 'x: &x {k: 1}\ny: &y {j: 1}\nz:\n  <<: *x\n  <<: *y\n' > "$work/two-merges.yaml"
if check "$work/two-merges.yaml" >/dev/null; then fail "a second merge key passed"; fi
: > "$work/empty.yaml"
if check "$work/empty.yaml" >/dev/null; then fail "empty input passed"; fi
echo "ok: quoted repeats, second merge keys and empty input fail; one merge passes"
