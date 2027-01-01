#!/usr/bin/env bash
# The jobs that fetch the map's earlier renderer build: what the chart lets them
# touch, and the script they run, taken from the rendered chart
# with a stand-in for `aws` that serves a local file.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/minecraft-fwb"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }
check() { if [ "$2" != "$3" ]; then echo "FAIL: $1: expected '$3', got '$2'"; [ ! -f "$work/last.log" ] || cat "$work/last.log"; exit 1; fi; echo "ok: $1"; }

render() {
  helm template jdwillmsen-minecraft-fwb-prd "$chart" --namespace jdwillmsen-prd \
    -f "$chart/values.yaml" -f "$chart/values-prd.yaml" \
    -f "$chart/values-console-bridge.yaml" -f "$chart/values-map-pack.yaml" "$@"
}
render --set map.rendererCopy.enabled=false >"$work/off.yaml"
render >"$work/on.yaml"
[ "$(grep -c 'renderer-copy\|renderer-check\|renderer-restore' "$work/off.yaml" || :)" = 0 ] ||
  fail "something of the renderer copy renders with the switch off"
echo "ok: nothing renders while the switch is off"
render --set map.rendererCopy.secretStore.name=other \
  --set map.rendererCopy.secretStore.kind=SecretStore --set map.rendererCopy.endpoint=https://moved.invalid >"$work/moved.yaml"
grep -A2 'secretStoreRef:' "$work/moved.yaml" | grep -q 'name: other' || fail "the store is not a setting"
grep -q 'https://moved.invalid' "$work/moved.yaml" || fail "the address is not a setting"
echo "ok: the store and the address are settings"

python3 - "$work" "$chart/README.md" <<'PY'
import sys, yaml
work = sys.argv[1]
def load(name):
    return {(d['kind'], d['metadata']['name']): d
            for d in yaml.safe_load_all(open(f'{work}/{name}.yaml')) if d}
on, off = load('on'), load('off')

def expect(what, got, want):
    if got != want:
        sys.exit(f'FAIL: {what}: expected {want!r}, got {got!r}')
    print(f'ok: {what}')

expect('the jobs add objects and change no other, so no pod restarts',
       (sorted(k for k in off if off[k] != on.get(k)), sorted(k[0] for k in set(on) - set(off))),
       ([], ['ConfigMap', 'CronJob', 'CronJob', 'ExternalSecret']))

secret = on['ExternalSecret', 'jdwillmsen-minecraft-fwb-prd-map-renderer-copy']
stores = {d['spec']['secretStoreRef']['name'] for (k, n), d in off.items() if k == 'ExternalSecret' and 'secretStoreRef' in d['spec']}
expect("the key comes from a store the chart's other secrets use",
       (secret['spec']['secretStoreRef']['kind'], secret['spec']['secretStoreRef']['name'] in stores), ('ClusterSecretStore', True))

for mode in ('check', 'restore'):
    cron = on['CronJob', f'jdwillmsen-minecraft-fwb-prd-map-renderer-{mode}']['spec']
    job = cron['jobTemplate']['spec']
    pod = job['template']['spec']
    box = pod['containers'][0]
    env = {e['name']: e for e in box['env']}
    expect(f'{mode}: suspended', cron['suspend'], True)
    expect(f'{mode}: one attempt', job['backoffLimit'], 0)
    expect(f'{mode}: no service account token', pod['automountServiceAccountToken'], False)
    expect(f'{mode}: the map user', (pod['securityContext']['runAsUser'], pod['securityContext']['fsGroup']), (1000, 2000))
    expect(f'{mode}: non-root, read-only, no capabilities',
           (pod['securityContext']['runAsNonRoot'], box['securityContext']['readOnlyRootFilesystem'],
            box['securityContext']['capabilities']['drop']), (True, True, ['ALL']))
    expect(f'{mode}: bounded', sorted(box['resources']['limits']), ['cpu', 'memory'])
    for key in ('AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY'):
        expect(f'{mode}: {key} only by reference', sorted(env[key]), ['name', 'valueFrom'])
    expect(f'{mode}: told which mode it is', env['MODE']['value'], mode)
    if mode == 'restore':
        data = next(m for m in box['volumeMounts'] if m['name'] == 'data')
        expect('restore: only the builds are mounted', (data['mountPath'], data['subPath'], env['TOOLS_DIR']['value']),
               ('/data/tools/unmined', 'tools/unmined', '/data/tools/unmined'))
        expect('restore: stale staging is judged by the deadline', env['MAX_RUN_SECONDS']['value'], str(job['activeDeadlineSeconds']))
    claims = [v['persistentVolumeClaim']['claimName'] for v in pod['volumes'] if 'persistentVolumeClaim' in v]
    expect(f'{mode}: claims mounted', claims, [] if mode == 'check' else ['jdwillmsen-minecraft-fwb-prd-map'])

restore = on['CronJob', 'jdwillmsen-minecraft-fwb-prd-map-renderer-restore']['spec']['jobTemplate']['spec']['template']
term = restore['spec']['affinity']['podAffinity']['requiredDuringSchedulingIgnoredDuringExecution'][0]
map_labels = on['Deployment', 'jdwillmsen-minecraft-fwb-prd-map']['spec']['template']['metadata']['labels']
expect('restore: on the node of the map pod', term['labelSelector']['matchLabels'].items() <= map_labels.items(), True)
expect('restore: not selected as the map', restore['metadata']['labels']['app'] != map_labels['app'], True)

import re
readme = open(sys.argv[2]).read()
names = {n for k, n in on if k == 'CronJob'}
told = {n.replace('$map', re.search(r'^map=(\S+)$', readme, re.M).group(1)) for n in re.findall(r'--from=cronjob/(\S+)', readme) if 'renderer' in n}
expect('the README names CronJobs that render', (len(told), told - names), (2, set()))

script = on['ConfigMap', 'jdwillmsen-minecraft-fwb-prd-map-renderer-copy']['data']['map-renderer-copy.sh']
open(f'{work}/copy.sh', 'w').write(script)
PY

build=$(printf 'a%.0s' {1..64})
mkdir -p "$work/bin" "$work/src/$build/lib"
printf '#!/bin/sh\necho renderer\n' >"$work/src/$build/unmined-cli"
chmod 755 "$work/src/$build/unmined-cli"
echo data >"$work/src/$build/lib/data.bin"
tar -C "$work/src" -czf "$work/copy.tar.gz" "$build"
sum=$(sha256sum "$work/copy.tar.gz" | cut -d' ' -f1)

cat >"$work/bin/aws" <<'SH'
#!/bin/sh
for out; do :; done
[ -z "${FAKE_AWS_FAILS:-}" ] || exit 255
cp "$FAKE_OBJECT" "$out"
SH
chmod 755 "$work/bin/aws"

run() {
  env PATH="$work/bin:$PATH" FAKE_OBJECT="$work/copy.tar.gz" \
    S3_ENDPOINT=https://store.invalid S3_REGION=r S3_BUCKET=b S3_OBJECT=o S3_CA_FILE=/dev/null MAX_RUN_SECONDS=900 \
    ARCHIVE_SHA256="$sum" BUILD_DIR="$build" TOOLS_DIR="$work/data/tools/unmined" \
    "$@" bash "$work/copy.sh" >"$work/last.log" 2>&1
}
rc() { if run "$@"; then echo 0; else echo 1; fi; }
tools="$work/data/tools/unmined"
listing() { find "$work/data" -printf '%P %y %m\n' 2>/dev/null | sort; }

check "check passes with a good copy" "$(rc MODE=check)" 0
check "check writes nothing to a volume" "$(listing)" ""
check "a wrong sha256 is refused" "$(rc MODE=check ARCHIVE_SHA256=deadbeef)" 1
check "a fetch that fails is reported" "$(rc MODE=check FAKE_AWS_FAILS=1)" 1
check "an unknown mode is refused" "$(rc MODE=delete)" 1
check "a restore refuses a volume with no renderer directory" "$(rc MODE=restore)" 1
check "and creates nothing on it" "$(listing)" ""

mkdir -p "$tools/other" "$work/data/tiles"
echo keep >"$work/data/tiles/0.png"
echo keep >"$tools/other/unmined-cli"
before=$(listing)
check "a wrong sha256 is refused on a volume" "$(rc MODE=restore ARCHIVE_SHA256=deadbeef)" 1
check "and leaves the volume as it was" "$(listing)" "$before"

check "a missing build is restored" "$(rc MODE=restore)" 0
check "the restored build is executable" "$("$tools/$build/unmined-cli")" renderer
check "the restored build matches the copy" "$(diff -r "$work/src/$build" "$tools/$build" && echo same)" same
check "no staging directory is left" "$(find "$tools" -maxdepth 1 -name '.restore-*' | wc -l)" 0

echo made-by-renderer >"$tools/$build/settings.json"
inode=$(stat -c %i "$tools/$build")
check "a good build is left alone" "$(rc MODE=restore)" 0
check "it is the same directory" "$(stat -c %i "$tools/$build")" "$inode"
check "nothing was set aside" "$(find "$tools" -maxdepth 1 -name '*.failed-*' | wc -l)" 0

echo damaged >"$tools/$build/lib/data.bin"
check "a damaged build is replaced" "$(rc MODE=restore)" 0
check "with the copy's content" "$(cat "$tools/$build/lib/data.bin")" data
check "the damaged one is kept" "$(cat "$tools/$build".failed-*/lib/data.bin)" damaged
check "tiles are untouched" "$(cat "$work/data/tiles/0.png")" keep
check "other builds are untouched" "$(cat "$tools/other/unmined-cli")" keep

mkdir -p "$tools/.restore-1000-aaaaaa" "$tools/.restore-$(date +%s)-bbbbbb" "$tools/.restore-other"
check "a restore after an interrupted one succeeds" "$(rc MODE=restore)" 0
check "staging older than a run may last is removed, anything else kept" \
  "$(cd "$tools" && find . -maxdepth 1 -name '.restore-*' -printf '%f\n' | sed 's/-[0-9]*-bbbbbb/-recent/' | sort | tr '\n' ' ')" \
  ".restore-other .restore-recent "

chmod 644 "$work/src/$build/unmined-cli"
tar -C "$work/src" -czf "$work/copy.tar.gz" "$build"
sum=$(sha256sum "$work/copy.tar.gz" | cut -d' ' -f1)
check "an archive whose renderer is not executable is refused" "$(rc MODE=check)" 1
check "and says so" "$(grep -c 'is not executable' "$work/last.log")" 1
