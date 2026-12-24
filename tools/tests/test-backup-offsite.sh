#!/usr/bin/env bash
# The off-site copy of the world archives, run as shipped.
#
# The script is taken from the rendered chart and run in the pinned rclone
# image, with local directories standing in for the archive claim and for
# Drive. rclone's own `alias` and `crypt` backends make the stand-ins behave
# like the real remote for everything the script depends on: listing, sizes,
# exit code 3 for a missing directory, copyto, deletefile and `about`.
#
# Also proves the chart renders nothing while the flag is off.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/minecraft-fwb"
work="$(mktemp -d)"
IMG=""
cleanup() {
  # Files written by the container's uid cannot be removed by this user.
  [ -z "$IMG" ] || docker run --rm -v "$work:/w" --entrypoint rm "$IMG" -rf /w/data >/dev/null 2>&1 || :
  rm -rf "$work"
}
trap cleanup EXIT

fail() { echo "FAIL: $1"; exit 1; }
check() { if [ "$2" != "$3" ]; then echo "FAIL: $1: expected '$3', got '$2'"; [ ! -f "$work/last.log" ] || cat "$work/last.log"; exit 1; fi; echo "ok: $1"; }

render() { helm template minecraft-fwb-prd "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" "$@"; }

render > "$work/off.yaml"
check "nothing off-site renders while the flag is off" "$(grep -c 'backup-offsite\|rclone-offsite-drive' "$work/off.yaml" || :)" 0
# Unquoted, as a values file or --set would give it: the render-time guard has
# to accept a plain integer, and the job must be handed exactly that.
render --set backup.offsite.enabled=true --set backup.minBytes=1000000 > "$work/on.yaml"
for kind in CronJob Deployment ExternalSecret ServiceMonitor; do
  [ "$(grep -c "^kind: $kind\$" "$work/on.yaml")" -gt "$(grep -c "^kind: $kind\$" "$work/off.yaml")" ] \
    || fail "enabling the flag does not render a $kind"
done
if render --set backup.offsite.enabled=true --set backup.offsite.driveBudgetBytes=6Gi >/dev/null 2>&1; then
  fail "a budget with a Gi suffix was accepted"
fi
# A zero interval would rewrite the exporter's payload in a busy loop.
for v in 0 -5 abc; do
  if render --set backup.offsite.enabled=true --set-string backup.offsite.exporter.refreshSeconds="$v" >/dev/null 2>&1; then
    fail "an exporter refresh interval of '$v' was accepted"
  fi
done
echo "ok: a budget with a Gi suffix is refused"
if render --set backup.offsite.enabled=true --set-string backup.minBytes=100MB >/dev/null 2>&1; then
  fail "a minBytes with a unit suffix was accepted"
fi
echo "ok: a minBytes with a unit suffix is refused"

python3 -I - "$work" <<'PY'
import sys, yaml
work = sys.argv[1]
for d in yaml.safe_load_all(open(work + "/on.yaml")):
    if not d:
        continue
    if d["kind"] == "ConfigMap" and d["metadata"]["name"].endswith("-backup-offsite-script"):
        open(work + "/backup-offsite.sh", "w").write(d["data"]["backup-offsite.sh"])
    if d["kind"] == "CronJob" and d["metadata"]["name"].endswith("-backup-offsite"):
        c = d["spec"]["jobTemplate"]["spec"]["template"]["spec"]["initContainers"][0]
        open(work + "/image", "w").write(c["image"])
        open(work + "/minbytes", "w").write([e["value"] for e in c["env"] if e["name"] == "MIN_BYTES"][0])
        env = {e["name"]: e.get("value") for e in c["env"]}
        open(work + "/bwlimit", "w").write(env.get("RCLONE_BWLIMIT") or "")
        p = d["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
        open(work + "/publish.sh", "w").write(p["args"][0].replace("/var/run/secrets/kubernetes.io/serviceaccount", work).replace("/result/", work + "/publish/"))
PY
[ -s "$work/backup-offsite.sh" ] || fail "the chart does not ship the off-site script"
cmp -s "$work/backup-offsite.sh" "$chart/scripts/backup-offsite.sh" || fail "the shipped ConfigMap differs from scripts/backup-offsite.sh"
chmod +x "$work/backup-offsite.sh"
IMG="$(cat "$work/image")"

check "the upload is capped by default" "$(cat "$work/bwlimit")" 2M
if render --set backup.offsite.enabled=true --set-string backup.offsite.bandwidthLimit=fast >/dev/null 2>&1; then
  fail "a bandwidth limit that is not a rate was accepted"
fi
echo "ok: a bandwidth limit that is not a rate is refused"

# The publish step, with a kubectl that cannot read the ConfigMap: a run with no
# new freshness line must not write over the one already published.
mkdir -p "$work/publish" "$work/kube"
echo jdwillmsen-prd > "$work/namespace"
cat > "$work/kube/kubectl" <<SH
#!/bin/sh
echo "\$1" >> "$work/kubectl.log"
[ "\$1" != get ]
SH
chmod +x "$work/kube/kubectl"
echo 'offsite_remote_used_bytes{remote="drive"} 1' > "$work/publish/world.gauges"
: > "$work/publish/failed"
: > "$work/kubectl.log"
rc_publish=0
PATH="$work/kube:$PATH" METRICS_CM=m bash "$work/publish.sh" >"$work/last.log" 2>&1 || rc_publish=$?
check "a failed read of the published metrics fails the run" "$([ "$rc_publish" != 0 ] && echo yes || echo no)" yes
check "and writes nothing over them" "$(grep -c '^patch$' "$work/kubectl.log" || :)" 0

if ! command -v docker >/dev/null 2>&1; then
  echo "SKIP: docker is not available, so the copy logic was not run"
  exit 0
fi

rc() { docker run --rm -u "$(id -u)" -e HOME=/tmp -e RCLONE_CONFIG=/w/rclone.conf -v "$work:/w" --entrypoint rclone "$IMG" "$@"; }
OB="$(docker run --rm --entrypoint rclone "$IMG" obscure testpass)"
cat > "$work/rclone.conf" <<CONF
[offsite-drive]
type = alias
remote = /w/data/drive
[offsite-drive-crypt]
type = crypt
remote = offsite-drive:jdwlabs-offsite
password = $OB
password2 = $OB
filename_encryption = standard
directory_name_encryption = true
CONF

# Stands in for a transfer that lands short: the copy exits 0 but the remote
# holds fewer bytes than the source, which is what the size check exists for.
mkdir -p "$work/shim"
cat > "$work/shim/rclone" <<'SH'
#!/bin/sh
if [ "$1" = copyto ]; then
  head -c 100 "$2" > /tmp/short
  shift 2
  exec /usr/local/bin/rclone copyto /tmp/short "$@"
fi
exec /usr/local/bin/rclone "$@"
SH
chmod +x "$work/shim/rclone"

SRC="$work/data/backup"
mkdir -p "$SRC" "$work/data/drive" "$work/data/result"
# A real gzip stream of about $2 bytes; $3 is the chunk count its meta records,
# empty for an archive that was not counted.
archive() {
  head -c "$2" /dev/urandom | gzip -n1 > "$SRC/fwb-$1.tar.gz"
  { echo quiesced=1; [ -z "${3-100}" ] || echo "chunks=${3-100}"; echo lost=0; } > "$SRC/fwb-$1.tar.gz.meta"
}
bytes() { stat -c %s "$1"; }
for s in 20261128T040059Z 20261129T040059Z 20261130T040059Z; do archive "$s" 2000000; done
# Things on the claim that are not archives: a partial, a staging directory
# and a manual archive, none of which may travel.
head -c 5000 /dev/zero > "$SRC/fwb-20261130T040059Z.tar.gz.partial"
mkdir -p "$SRC/.stage" && head -c 5000 /dev/zero > "$SRC/.stage/x"
head -c 5000 /dev/zero > "$SRC/fwb-incident-manual.tar.gz"
# A database dump already in the shared Drive folder, which counts against the
# budget and must survive every expiry.
head -c 3000000 /dev/zero > "$work/data/prd-dump.sql.gz"

run() {
  docker run --rm -u "$(id -u)" -e HOME=/tmp -v "$work:/w" -w /w --entrypoint sh \
    -e PATH="${SHIM:-}/usr/local/bin:/usr/bin:/bin" \
    -e RCLONE_CONFIG=/w/rclone.conf -e RESULT_DIR=/w/data/result \
    -e SRC=/w/data/backup -e DEST=offsite-drive-crypt:world \
    -e DRIVE_RAW=offsite-drive:jdwlabs-offsite -e DRIVE_ROOT=offsite-drive: \
    -e KEEP=2 -e REGRESS_PCT=2 -e ACK_DIR=/w/data/ack -e DRIVE_BUDGET_BYTES="${BUDGET:-100000000}" \
    -e DRIVE_WORLD_BUDGET_BYTES="${WORLD_BUDGET:-${BUDGET:-100000000}}" \
    -e DRIVE_MIN_FREE_BYTES="${MIN_FREE:-1000}" -e MIN_BYTES="$(cat "$work/minbytes")" \
    -e MAX_AGE_SECONDS=129600 -e BACKUP_JOB=minecraft-fwb-prd-backup-offsite \
    "$IMG" /w/backup-offsite.sh > "$work/last.log" 2>&1
}
remote() { rc lsf offsite-drive-crypt:world | sort | tr '\n' ' '; }
failed() { wc -l < "$work/data/result/failed" | tr -d ' '; }
epoch() { date -u -d "$1" +%s; }

rc copyto /w/data/prd-dump.sql.gz offsite-drive-crypt:db/prd/prd-dump.sql.gz
run
check "first run records no failure" "$(failed)" 0
check "first run copies the newest two archives and their metas" "$(remote)" \
  "fwb-20261129T040059Z.tar.gz fwb-20261129T040059Z.tar.gz.meta fwb-20261130T040059Z.tar.gz fwb-20261130T040059Z.tar.gz.meta "
check "freshness is the newest archive's stamp" \
  "$(grep '^backup_last_success_timestamp_seconds' "$work/data/result/world.prom" | sed 's/.* //')" \
  "$(epoch '2026-11-30 04:00:59')"
check "the artifact bytes are the archive's" \
  "$(grep '^backup_last_artifact_bytes' "$work/data/result/world.prom" | sed 's/.* //')" \
  "$(bytes "$SRC/fwb-20261130T040059Z.tar.gz")"
check "the guard's gauges are reported" "$(grep -c '^offsite_remote_\(used\|free\)_bytes{remote="drive"} [0-9]' "$work/data/result/world.gauges")" 2

run
check "a rerun records no failure" "$(failed)" 0
check "a rerun copies nothing" "$(grep -c 'already off-site' "$work/last.log")" 1
check "a rerun leaves the same files" "$(remote | wc -w | tr -d ' ')" 4

archive 20261201T040059Z 2100000
run
check "a newer archive expires exactly the oldest" "$(remote)" \
  "fwb-20261130T040059Z.tar.gz fwb-20261130T040059Z.tar.gz.meta fwb-20261201T040059Z.tar.gz fwb-20261201T040059Z.tar.gz.meta "
check "files outside world/ survive the expiry" "$(rc lsf offsite-drive-crypt:db/prd)" "prd-dump.sql.gz"

archive 20261202T040059Z 2200000
BUDGET=9000000 run
check "an over-budget upload is refused" "$(grep -c 'exceeds the 9000000 byte budget' "$work/data/result/failed")" 1
check "the refusal uploaded and expired nothing" "$(remote)" \
  "fwb-20261130T040059Z.tar.gz fwb-20261130T040059Z.tar.gz.meta fwb-20261201T040059Z.tar.gz fwb-20261201T040059Z.tar.gz.meta "
check "a refusal publishes no freshness" "$([ -e "$work/data/result/world.prom" ] && echo yes || echo no)" no
MIN_FREE=999999999999 run
check "a low-free-space upload is refused" "$(grep -c 'leaves less than' "$work/data/result/failed")" 1
check "the low-space refusal changed nothing" "$(remote | wc -w | tr -d ' ')" 4

SHIM=/w/shim: run
check "a short copy is a failure" "$(grep -c "off-site (floor" "$work/data/result/failed" || :)" 1
check "a short copy publishes no freshness" "$([ -e "$work/data/result/world.prom" ] && echo yes || echo no)" no
check "a failed upload expires nothing" "$(rc lsf offsite-drive-crypt:world | grep -c '20261130T040059Z')" 2
check "files outside world/ survive a failed run" "$(rc lsf offsite-drive-crypt:db/prd)" "prd-dump.sql.gz"

# The short copy left a wrong-sized file behind; the next honest run replaces
# it, and only then does the oldest expire.
run
check "the next honest run records no failure" "$(failed)" 0
check "it replaces the short copy and expires the oldest" "$(remote)" \
  "fwb-20261201T040059Z.tar.gz fwb-20261201T040059Z.tar.gz.meta fwb-20261202T040059Z.tar.gz fwb-20261202T040059Z.tar.gz.meta "

# The source shrinks to one archive (a restore, a bad retention run): the
# off-site set must not lose anything it cannot replace.
find "$SRC" -name 'fwb-2026120[1]*' -delete
find "$SRC" \( -name 'fwb-2026112*' -o -name 'fwb-2026113*' \) -delete
run
check "a source with fewer than KEEP archives deletes nothing off-site" "$(remote | wc -w | tr -d ' ')" 4
check "the shrink is not a failure" "$(failed)" 0

# The source is older than what is off-site: nothing newer off-site may go.
rm -f "$SRC"/fwb-20261202*
archive 20261128T040059Z 2000000
archive 20261129T040059Z 2000000
run
check "an older source keeps the newer off-site copies" "$(rc lsf offsite-drive-crypt:world | grep -c '^fwb-2026120[12]T040059Z.tar.gz$')" 2
check "an older source expires nothing" "$(grep -c 'expired' "$work/last.log" || :)" 0
# Each case below starts from two good archives off-site and nothing else.
fresh() {
  rm -rf "$SRC"/fwb-* "$work/data/drive"/* "$work/data/ack"/*
  archive 20261210T040059Z 2000000
  archive 20261211T040059Z 2000000
  run
}
off_bytes() { rc lsf offsite-drive-crypt:world --format s --include "fwb-$1.tar.gz"; }
have() { rc lsf offsite-drive-crypt:world --include "fwb-$1.tar.gz" | wc -l | tr -d ' '; }
mkdir -p "$work/data/ack"

# A damaged local archive must never cost the good copy of the same name.
for damage in 500000:"below the size floor" 1500000:"smaller than the copy off-site"; do
  fresh
  good="$(off_bytes 20261211T040059Z)"
  truncate -s "${damage%%:*}" "$SRC/fwb-20261211T040059Z.tar.gz"
  run
  check "an archive ${damage#*:} does not overwrite the good copy" "$(off_bytes 20261211T040059Z)" "$good"
  check "an archive ${damage#*:} is a failure" "$([ "$(failed)" -gt 0 ] && echo yes || echo no)" yes
  check "an archive ${damage#*:} publishes no freshness" "$([ -e "$work/data/result/world.prom" ] && echo yes || echo no)" no
done
fresh
good="$(off_bytes 20261211T040059Z)"
head -c 2500000 /dev/urandom > "$SRC/fwb-20261211T040059Z.tar.gz"
run
check "a larger file that is not a gzip stream does not overwrite the good copy" "$(off_bytes 20261211T040059Z)" "$good"
fresh
archive 20261212T040059Z 2000000
truncate -s 1500000 "$SRC/fwb-20261212T040059Z.tar.gz"
run
check "a truncated new archive is not uploaded" "$(have 20261212T040059Z)" 0
check "a truncated new archive expires nothing" "$(have 20261210T040059Z)" 1

# Two nights of a gutted world must not push out the last good one.
fresh
archive 20261212T040059Z 2000000 10
run
archive 20261213T040059Z 2000000 10
run
check "the last good worlds survive two gutted nights" "$(have 20261210T040059Z)$(have 20261211T040059Z)" 11
check "a held expiry is a failure" "$(grep -c 'expiry held' "$work/data/result/failed" || :)" 1
check "a held expiry still publishes freshness for what did land" "$([ -e "$work/data/result/world.prom" ] && echo yes || echo no)" yes
# An acknowledged baseline is how an intended shrink releases the hold, as it
# does for the archives on the claim.
echo 20261212T040059Z > "$work/data/ack/baseline"
run
check "an acknowledged baseline releases the hold" "$(remote | wc -w | tr -d ' ')" 4
check "the released run records no failure" "$(failed)" 0
for case in ":an uncounted world" "97:a world 3% down"; do
  fresh
  archive 20261212T040059Z 2000000 "${case%%:*}"
  run
  check "${case#*:} expires nothing" "$(have 20261210T040059Z)" 1
done
fresh
archive 20261212T040059Z 2000000 98
run
check "a world within the retention margin still expires" "$(have 20261210T040059Z)$(failed)" 00
fresh
archive 20261212T040059Z 2000000
sed -i 's/^lost=0$/lost=5/' "$SRC/fwb-20261212T040059Z.tar.gz.meta"
run
check "a world with chunks in the loss ledger expires nothing" "$(have 20261210T040059Z)" 1
# A valid archive that is merely smaller than the good copy of its name.
fresh
good="$(off_bytes 20261211T040059Z)"
archive 20261211T040059Z 1500000
run
check "a smaller but valid archive does not overwrite the good copy" "$(off_bytes 20261211T040059Z)" "$good"

# Held copies pile up until there is no room for another.
full() { BUDGET=7000000 run; }
fresh
archive 20261212T040059Z 2000000 10
full
archive 20261213T040059Z 2000000 10
full
check "a full budget under a hold deletes nothing" \
  "$(have 20261210T040059Z)$(have 20261211T040059Z)$(have 20261212T040059Z)$(have 20261213T040059Z)" 1110
check "and says the expiry is held" "$(grep -c 'expiry held' "$work/data/result/failed" || :)" 1
echo 20261212T040059Z > "$work/data/ack/baseline"
full
check "an acknowledged baseline frees room and the upload lands" \
  "$(have 20261210T040059Z)$(have 20261211T040059Z)$(have 20261212T040059Z)$(have 20261213T040059Z)" 0011
check "with no failure" "$(failed)" 0

# The world may not grow into the share the database dumps need.
fresh
archive 20261212T040059Z 2000000 10
WORLD_BUDGET=5000000 run
check "a world copy past its own share is refused" "$(have 20261212T040059Z)" 0
check "and the refusal names the share" "$(grep -c 'share' "$work/data/result/failed" || :)" 1
fresh
archive 20261212T040059Z 2000000
BUDGET=999999999999999 WORLD_BUDGET=100000000 run
check "free space the dumps have yet to use is held back for them" \
  "$(grep -c 'leaves less than' "$work/data/result/failed" || :)$(have 20261212T040059Z)" 10
echo "all backup-offsite checks passed"
