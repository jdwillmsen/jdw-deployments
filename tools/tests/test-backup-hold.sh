#!/usr/bin/env bash
# Runs the backup job's own script against a fake server whose console is as
# busy as the real one.
#
# The script finds out which files to copy by sending `save query` and reading
# the server's reply off the console. That console is shared: the map's live
# layer writes several lines a second, and on 2026-10-06 the reply was no
# longer in the 20 lines the script read, so the hold was abandoned and the
# cold copy that followed failed. The fake honours --tail and --since as the
# real kubectl does, which is the property that failure depended on: the reply
# is FAKE_REPLY_AGE seconds old, the map's lines are newer, and a reader gets
# only what its window reaches.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/minecraft-fwb"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template jdwillmsen-minecraft-fwb-prd "$chart" -n jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" \
  -f "$chart/values-console-bridge.yaml" > "$work/rendered.yaml"

# The script and its environment as the CronJob carries them.
python3 - "$work/rendered.yaml" "$work" <<'PY' || fail "could not extract the backup script from the chart"
import shlex, sys, yaml
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and doc.get("kind") == "CronJob" and doc["metadata"]["name"].endswith("-backup"):
        c = doc["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
        open(sys.argv[2] + "/backup.sh", "w").write(c["args"][0])
        with open(sys.argv[2] + "/env", "w") as env:
            for e in c.get("env", []):
                if "value" in e:
                    env.write("export %s=%s\n" % (e["name"], shlex.quote(str(e["value"]))))
        break
else:
    sys.exit("no backup CronJob rendered")
PY

# Staged outside the container's own paths, so the suite needs no root and no
# volume.
mkdir -p "$work/sa" "$work/backup" "$work/bin"
echo -n "test-ns" > "$work/sa/namespace"
# The retention script comes from the chart's own file. Copied to a name with no
# "/backup" in its path, which the substitution below would otherwise mangle.
cp "$chart/scripts/backup-retention.py" "$work/bin/retention.py"
sed -i -e "s|/opt/retention/backup-retention.py|$work/bin/retention.py|g" \
       -e "s|/tmp/archive-metrics.txt|$work/archive-metrics.txt|g" \
       -e "s|/tmp/chunks-backfill.txt|$work/chunks-backfill.txt|g" \
       -e "s|/var/run/secrets/kubernetes.io/serviceaccount/namespace|$work/sa/namespace|" \
       -e "s|/data/worlds|$work/worlds|g" -e "s|/backup|$work/backup|g" \
       -e "s|/tmp/metrics.txt|$work/metrics.txt|g" "$work/backup.sh"

# shellcheck disable=SC1091  # written above from the rendered chart
. "$work/env"
level="${LEVEL_NAME:?the backup CronJob names no level}"
mkdir -p "$work/worlds/$level/db"
head -c 4096 /dev/urandom > "$work/worlds/$level/db/000001.ldb"
head -c 4096 /dev/urandom > "$work/worlds/$level/db/MANIFEST-000001"
head -c 2048 /dev/urandom > "$work/worlds/$level/level.dat"
# The server commits fewer bytes than the first file holds on disk, as it does
# for a file LevelDB is still appending to.
manifest="$level/db/000001.ldb:1000, $level/db/MANIFEST-000001:4096, $level/level.dat:2048"

cat > "$work/bin/kubectl" <<'SHIM'
#!/usr/bin/env bash
case "$1" in
  get)
    case "$*" in
      *--raw*)
        # The map's census, as the API server proxy would serve it.
        printf 'mcmap_world_chunks{dimension="overworld"} 1000\nmcmap_world_chunks{dimension="end"} 34\n'
        printf 'mcmap_world_chunks_lost{dimension="overworld"} 7\n'
        printf 'mcmap_world_census_last_success_timestamp_seconds %s\n' "$(date +%s)" ;;
      *statefulset*) printf 1 ;;
      *phase*)       printf "${FAKE_PHASE:-Running}" ;;
      *metadata.uid*)
        # With FAKE_STOP_DURING_COPY the pod is being deleted by the time it
        # is asked a second time, as after a rollout lands mid-copy.
        n="$(cat "$CAPTURE.ids" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$CAPTURE.ids"
        if [[ -n "${FAKE_DELETING:-}" ]] || [[ -n "${FAKE_STOP_DURING_COPY:-}" && "$n" -ge 1 ]]; then printf 'u1/2026-12-01T00:00:00Z/0'; else printf 'u1//0'; fi ;;
      *Ready*)       printf True ;;
    esac ;;
  exec)
    shift; while [[ "$1" != "--" ]]; do shift; done; shift 2
    printf '%s\n' "$*" >> "$CAPTURE" ;;
  logs)
    tail="" since=""
    for arg in "$@"; do
      [[ "$arg" == --tail=* ]] && tail="${arg#--tail=}"
      [[ "$arg" == --since=* ]] && since="${arg#--since=}"
    done
    since="${since%s}"
    # The script sleeps two seconds between asking and reading, and each call
    # takes time of its own, so the reply is some seconds old when it is read.
    age="${FAKE_REPLY_AGE:-5}"
    {
      if [[ -z "$since" || "$age" -le "$since" ]]; then
        printf 'noise \x00 binary\n'
        echo '[2026-10-06 04:00:09:480 INFO] Data saved. Files are now ready to be copied.'
        echo "$FAKE_MANIFEST"
      fi
      for _ in $(seq 1 "${FAKE_NOISE:-0}"); do
        echo '[2026-10-06 04:00:10:607 INFO] [Scripting] MCMAP1 {"gen":28230,"kind":"tick","players":3,"mobs":362}'
      done
    } > "$CAPTURE.console"
    if [[ -n "$tail" ]]; then tail -n "$tail" "$CAPTURE.console"; else cat "$CAPTURE.console"; fi ;;
esac
exit 0
SHIM
chmod +x "$work/bin/kubectl"
# The save-hold Lease and the bridge's gauge are answered first, by the fake
# every job that takes the lock shares.
cat "$here/tools/tests/save-hold-shim.sh" "$work/bin/kubectl" > "$work/kubectl.full"
mv "$work/kubectl.full" "$work/bin/kubectl"
chmod +x "$work/bin/kubectl"

rc=0
# The rendered env carries the bridge's port, so every run goes through the
# guard; only the waits are shortened.
run() {
  : > "$work/sent"; rm -f "$work/sent.ids"; rm -rf "$work/backup" "$work/state"; mkdir -p "$work/backup" "$work/state"
  [[ -n "${STAGE_LEASE:-}" ]] && STATE_DIR="$work/state" "$work/bin/kubectl" __stage_lease "$STAGE_LEASE" 0 3600
  rc=0
  out="$(env PATH="$work/bin:$PATH" CAPTURE="$work/sent" FAKE_MANIFEST="$manifest" MIN_BYTES=1 \
    STATE_DIR="$work/state" HOSTNAME=backup-job HOLD_WAIT_SECONDS=2 HOLD_POLL_SECONDS=1 \
    timeout 120 bash "$work/backup.sh" 2>&1)" || rc=$?
}

# --- the reply is found however much else the console says ------------------
FAKE_NOISE=100 run
grep -q 'copied 3 files under hold' <<<"$out" || fail "the manifest was not read off a busy console: $out"
grep -q 'falling back to a cold copy' <<<"$out" && fail "a server that answered was treated as one that did not: $out"
[ "$rc" -eq 0 ] || fail "a held backup exited $rc: $out"
archive="$(find "$work/backup" -name 'fwb-*.tar.gz' | head -1)"
[ -n "$archive" ] || fail "no archive was written: $out"
size="$(tar xzf "$archive" -O "./$level/db/000001.ldb" | wc -c)"
[ "$size" -eq 1000 ] || fail "the archive holds $size bytes of a file the server committed 1000 of"
grep -q '^save hold$' "$work/sent" || fail "the server was never asked to hold"
[ "$(tail -1 "$work/sent")" = "save resume" ] || fail "the server was left held: $(tr '\n' ';' < "$work/sent")"
echo "  ok: a held backup reads its manifest through a console the map is writing to"

# --- and on a quiet console, as before --------------------------------------
run
grep -q 'copied 3 files under hold' <<<"$out" || fail "the manifest was not read off a quiet console: $out"
[ "$rc" -eq 0 ] || fail "a held backup on a quiet console exited $rc: $out"
echo "  ok: a quiet console still works"

# --- the archive records what it holds, and only a quiesced one gets a count --
meta="$(find "$work/backup" -name 'fwb-*.tar.gz.meta' | head -1)"
grep -q '^chunks=1034$' "$meta" || fail "a held archive was not given the map's count: $(cat "$meta")"
grep -q '^lost=7$' "$meta" || fail "the loss ledger was not recorded: $(cat "$meta")"
grep -q '^ldb_files=1$' "$meta" || fail "the table-file count was not recorded: $(cat "$meta")"
grep -q '^backup_archive_chunks{' "$work/archive-metrics.txt" || fail "per-archive metrics were not written"
grep -q '^backup_archive_chunks{' "$work/metrics.txt" || fail "per-archive metrics did not reach the published payload"
echo "  ok: a held archive is recorded with the census count"

# A pod stop sends the server `save resume` before `stop`, which releases this
# job's hold as well. The copy is kept, but not recorded as quiesced.
FAKE_STOP_DURING_COPY=1 run
[ "$rc" -eq 0 ] || fail "a backup whose server stopped mid-copy exited $rc: $out"
grep -q 'copied 3 files under hold' <<<"$out" || fail "the held copy was not kept: $out"
grep -q 'the hold no longer covered it' <<<"$out" || fail "the released hold was not reported: $out"
meta="$(find "$work/backup" -name 'fwb-*.tar.gz.meta' | head -1)"
grep -q '^quiesced=0$' "$meta" || fail "a copy whose hold was released was recorded as quiesced: $(cat "$meta")"
echo "  ok: a stop during the copy marks the archive unquiesced"

# A pod already being deleted when the hold was taken looks the same before
# and after, and must still count.
FAKE_DELETING=1 run
meta="$(find "$work/backup" -name 'fwb-*.tar.gz.meta' | head -1)"
grep -q '^quiesced=0$' "$meta" || fail "a copy from a pod already being deleted was recorded as quiesced: $(cat "$meta")"
echo "  ok: a pod already terminating at the hold marks the archive unquiesced"

# A cold copy (the server is not Ready but is meant to be running) is not the
# world the map counted, so it is recorded without a count. The ledger is still
# the live world's and is kept.
FAKE_PHASE=Pending run
[ "$rc" -eq 0 ] || fail "a cold backup exited $rc: $out"
grep -q 'falling back to a cold copy' <<<"$out" || fail "the cold path was not taken: $out"
meta="$(find "$work/backup" -name 'fwb-*.tar.gz.meta' | head -1)"
grep -q '^quiesced=0$' "$meta" || fail "expected an unquiesced archive: $(cat "$meta")"
grep -q '^chunks=' "$meta" && fail "an unquiesced archive was given the map's count: $(cat "$meta")"
grep -q '^lost=7$' "$meta" || fail "the ledger was not recorded for a cold archive: $(cat "$meta")"
grep -q 'reason="chunks-unknown"} 1' "$work/archive-metrics.txt" || fail "retention did not hold on an uncounted archive"
echo "  ok: a cold copy is not given a count and retention holds"

# A resume the bridge still owes is retried every five seconds until the
# server confirms one, so a hold taken now would be undone partway through the
# copy while the archive still said quiesced. The backup must not pause saving
# then, and must not resume a pause that is not its own.
[[ "$BRIDGE_PORT" == 8766 ]] || fail "the backup is not given the bridge's port: '$BRIDGE_PORT'"
for held in "FAKE_OWED=1" "STAGE_LEASE=minecraft-fwb-census-abc"; do
  export "${held?}"
  run
  unset "${held%%=*}"
  [ "$rc" -eq 0 ] || fail "$held: the backup exited $rc: $out"
  grep -q '^save hold$' "$work/sent" && fail "$held: saving was paused under another holder"
  grep -q '^save resume$' "$work/sent" && fail "$held: a pause the backup did not take was resumed"
  grep -q 'falling back to a cold copy' <<<"$out" || fail "$held: the backup did not copy cold: $out"
  meta="$(find "$work/backup" -name 'fwb-*.tar.gz.meta' | head -1)"
  grep -q '^quiesced=0$' "$meta" || fail "$held: a copy taken without a hold was recorded as quiesced: $(cat "$meta")"
done
echo "  ok: with saving held by the bridge or another job, the backup neither pauses nor resumes and records a cold copy"

# A map snapshot that ends inside the wait only delays the hold.
FAKE_OWED_CALLS=1 run
grep -q 'copied 3 files under hold' <<<"$out" || fail "a snapshot ending inside the wait cost the hold: $out"
[ "$(tail -1 "$work/sent")" = "save resume" ] || fail "the server was left held: $(tr '\n' ';' < "$work/sent")"
echo "  ok: a map snapshot ending inside the wait only delays the hold"

# A census that cannot be read is logged with its error, not swallowed, and the
# backup still completes.
cat > "$work/bin/kubectl-denied" <<'SHIM'
#!/usr/bin/env bash
if [[ "$1" == get && "$*" == *--raw* ]]; then echo 'Error from server (Forbidden): services/proxy denied' >&2; exit 1; fi
exec "$(dirname "$0")/kubectl" "$@"
SHIM
chmod +x "$work/bin/kubectl-denied"
mv "$work/bin/kubectl" "$work/bin/kubectl-real"; sed -i 's|/kubectl" "\$@"|/kubectl-real" "$@"|' "$work/bin/kubectl-denied"; mv "$work/bin/kubectl-denied" "$work/bin/kubectl"
run
[ "$rc" -eq 0 ] || fail "a backup with an unreadable census exited $rc: $out"
grep -q 'reading the map census failed: Error from server (Forbidden)' <<<"$out" || fail "the census error was swallowed: $out"
echo "  ok: an unreadable census is reported, not hidden"

# --- the acknowledgement unreadable: budget only, and the run still publishes --
python3 - "$work/bin/kubectl" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
t = t.replace('if [[ "$1" == get && "$*" == *--raw* ]]', 'if [[ "$1" == get && "$*" == *configmap*ack* ]]; then echo "Error: etcd timeout" >&2; exit 1; fi\nif [[ "$1" == get && "$*" == *--raw* ]]')
open(p, "w").write(t)
PY
run
[ "$rc" -eq 0 ] || fail "a backup with an unreadable acknowledgement exited $rc: $out"
grep -q 'deleting only what the byte budget needs tonight' <<<"$out" || fail "the unreadable acknowledgement was not reported: $out"
grep -q '^backup_retention_failed{.*} 0$' "$work/metrics.txt" || fail "the retention-failed gauge is missing from the payload"
echo "  ok: an unreadable acknowledgement degrades to budget-only"

# --- a retention crash carries the last metrics forward ---------------------
cp "$work/bin/retention.py" "$work/bin/retention.py.good"
printf 'import sys\nsys.exit(3)\n' > "$work/bin/retention.py"
run
[ "$rc" -eq 0 ] || fail "a retention crash failed the backup: $out"
grep -q 'carrying the previous per-archive metrics forward' <<<"$out" || fail "the crash was not reported: $out"
grep -q '^backup_retention_failed{.*} 1$' "$work/metrics.txt" || fail "the crash is not in the payload"
cp "$work/bin/retention.py.good" "$work/bin/retention.py"
echo "  ok: a retention crash is flagged and the backup still publishes"

echo "PASS"
