{{- /*
One lock for everything that pauses world saving or stops the server.

A server told to `stop` while saving is held never exits (hold-wedge-watchdog.yaml
has the 2026-11-18 incident), and a pause taken on top of another one is undone
by whichever owner resumes first, under the other's copy. The backup and the
census pause saving through the console, which the bridge cannot see, and the
bridge pauses it for map snapshots with no kube credentials to take a lock. So
the jobs share a Lease, and the bridge is read through its resume gauge.

The Lease is not rendered here: Argo would revert every write the jobs make to
it. The first job to need it creates it.
*/ -}}

{{- define "saveHold.lease" -}}
{{ .Release.Name }}-save-hold
{{- end -}}

{{- /*
Env for saveHold.lib. Call with (dict "root" $ "leaseSeconds" N "waitSeconds" N).
leaseSeconds is the job's own activeDeadlineSeconds; the Lease adds
saveHold.exitGraceSeconds, so it outlives anything the job can still send and
blocks nobody for much longer than the job could have run.
*/ -}}
{{- define "saveHold.env" -}}
{{- $r := .root -}}
- name: HOLD_LEASE
  value: {{ include "saveHold.lease" $r | quote }}
- name: HOLD_LEASE_SECONDS
  value: {{ add .leaseSeconds $r.Values.saveHold.exitGraceSeconds | quote }}
- name: HOLD_WAIT_SECONDS
  value: {{ .waitSeconds | quote }}
- name: HOLD_POLL_SECONDS
  value: {{ $r.Values.saveHold.pollSeconds | quote }}
# Empty without the bridge: there are then no bridge snapshots to wait for.
- name: BRIDGE_PORT
  value: {{ if $r.Values.global.consoleBridge.enabled }}{{ $r.Values.consoleBridge.service.port | quote }}{{ else }}""{{ end }}
{{- end -}}

{{- define "saveHold.rbac" -}}
# The shared save-hold Lease. create cannot be pinned to a name.
- apiGroups: ["coordination.k8s.io"]
  resources: ["leases"]
  verbs: ["create"]
- apiGroups: ["coordination.k8s.io"]
  resources: ["leases"]
  resourceNames: [{{ include "saveHold.lease" . | quote }}]
  verbs: ["get", "update"]
{{- end -}}

{{- /*
Bash functions, safe under set -e. Needs NS, SERVER_POD, SERVER_CONTAINER and
saveHold.env; python3 and kubectl in the job's image; curl and sh in the
server container.
*/ -}}
{{- define "saveHold.lib" -}}
# --- save-hold lock: rendered from templates/_save-hold.tpl ---
HOLD_HOLDER="${HOSTNAME:?}"
HOLD_BY=""
# 1 once a stop may have reached the server: the Lease then stays until it
# expires or the caller sees the restart and sets it back to 0, because
# released early a backup or census could hold saving on a server still
# shutting down, which never finishes stopping.
HOLD_KEEP=0

# Prints the Lease to write for "take" or "release", or exits 1: on take
# printing who holds it live, on release when this job is not the holder. An
# expired holder counts as none. The resourceVersion makes the write fail if
# anyone else wrote in between.
hold_lease_py='
import datetime, json, os, sys
action, name, ns, me, seconds = sys.argv[1:6]
now = datetime.datetime.now(datetime.timezone.utc)
cur = json.loads(os.environ["CUR"]) if os.environ.get("CUR") else None
spec = (cur or {}).get("spec") or {}
holder = spec.get("holderIdentity") or ""
live = False
if holder and spec.get("renewTime"):
    renewed = datetime.datetime.strptime(spec["renewTime"].split(".")[0].rstrip("Z"), "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc)
    live = now < renewed + datetime.timedelta(seconds=int(spec.get("leaseDurationSeconds") or 0))
if action == "take":
    if live and holder != me:
        print(holder)
        sys.exit(1)
    # A re-take by the live holder keeps its stamps: renewing would let a job
    # killed at its deadline block the others for longer than it could run.
    if not (live and holder == me):
        stamp = now.strftime("%Y-%m-%dT%H:%M:%S.%fZ")
        spec = {"holderIdentity": me, "leaseDurationSeconds": int(seconds), "acquireTime": stamp, "renewTime": stamp}
else:
    if holder != me:
        sys.exit(1)
    spec = {}
meta = {"name": name, "namespace": ns}
if cur:
    meta["resourceVersion"] = cur["metadata"]["resourceVersion"]
print(json.dumps({"apiVersion": "coordination.k8s.io/v1", "kind": "Lease", "metadata": meta, "spec": spec}))
'

hold_lease_take() {
  local cur out
  cur="$(timeout 10s kubectl get lease -n "$NS" "$HOLD_LEASE" -o json 2>/dev/null)" || cur=""
  if ! out="$(CUR="$cur" python3 -c "$hold_lease_py" take "$HOLD_LEASE" "$NS" "$HOLD_HOLDER" "$HOLD_LEASE_SECONDS" 2>/dev/null)"; then
    HOLD_BY="${out:-a lease that could not be read}"
    return 1
  fi
  # A get that failed for any reason other than absence makes this a create
  # of a Lease that exists, which fails: an unreadable lock is never taken.
  if [[ -n "$cur" ]]; then
    timeout 10s kubectl replace -f - <<<"$out" >/dev/null 2>&1
  else
    timeout 10s kubectl create -f - <<<"$out" >/dev/null 2>&1
  fi || { HOLD_BY="a lease write that failed or lost a race"; return 1; }
}

hold_lease_release() {
  local cur out
  [[ "$HOLD_KEEP" == 1 ]] && return 0
  cur="$(timeout 10s kubectl get lease -n "$NS" "$HOLD_LEASE" -o json 2>/dev/null)" || return 0
  out="$(CUR="$cur" python3 -c "$hold_lease_py" release "$HOLD_LEASE" "$NS" "$HOLD_HOLDER" 0 2>/dev/null)" || return 0
  timeout 10s kubectl replace -f - <<<"$out" >/dev/null 2>&1 || true
}

# Runs inside the server container. Reading the gauge in the same exec as the
# command leaves a bridge snapshot milliseconds, not a kubectl round trip, to
# start in between. An empty port skips the gauge (no bridge).
#   75 the bridge owes a resume; 76 the gauge is unreadable; 77 the resume
#   before a stop was not delivered, so the stop was not sent
# A stop resumes saving first: a pause whose job was killed before its resume
# ran outlives that job's Lease, shows on no gauge, and a stop on top of it
# never exits. The stopper holds the Lease and has just read no bridge pause,
# so only a map snapshot starting in the same milliseconds can be undone, and
# that costs one torn snapshot, not the world.
hold_guard_sh='
if [ -n "$1" ]; then
  owed="$(curl -s -m 5 "http://127.0.0.1:$1/metrics" | awk "\$1 == \"mc_console_bridge_snapshot_resume_owed\" { print \$2 }")"
  case "$owed" in 0) ;; 1) exit 75 ;; *) exit 76 ;; esac
fi
shift
[ "$#" -eq 0 ] && exit 0
if [ "$1" = stop ]; then send-command save resume >/dev/null || exit 77; fi
exec send-command "$@"
'

# hold_send <wait seconds> [console command...]
# Takes the Lease and sends the command while the bridge owes no resume,
# retrying both for up to <wait seconds>; with no command it only waits.
#   0  sent; the Lease is this job's until hold_lease_release
#   1  still held at the bound, nothing sent; HOLD_BY names the holder
#   2  the command may not have been delivered; the Lease is still this job's
#   3  HOLD_BEFORE_SEND failed; nothing sent and the Lease given back
# HOLD_BEFORE_SEND names a function run once the Lease is this job's, just
# before the send: a stopper reads its restart baseline there, so a restart
# during the wait cannot pass for the one its stop causes.
hold_send() {
  local wait="$1" deadline rc
  shift
  deadline=$(( SECONDS + wait ))
  while :; do
    if hold_lease_take; then
      if [[ -n "${HOLD_BEFORE_SEND:-}" ]] && ! "$HOLD_BEFORE_SEND"; then
        hold_lease_release
        return 3
      fi
      rc=0
      timeout 30s kubectl exec -n "$NS" "$SERVER_POD" -c "$SERVER_CONTAINER" -- sh -c "$hold_guard_sh" guard "$BRIDGE_PORT" "$@" >/dev/null 2>&1 || rc=$?
      # 75 and 76 held the stop back and 77 failed the resume before it, so
      # only those prove no stop was sent.
      [[ "${1:-}" == stop ]] && (( rc != 75 && rc != 76 && rc != 77 )) && HOLD_KEEP=1
      case "$rc" in
        0) return 0 ;;
        75) HOLD_BY="the console bridge, which owes a save resume" ;;
        76) HOLD_BY="the console bridge, whose resume gauge could not be read" ;;
        *)
          (( $# > 0 )) && return 2
          HOLD_BY="the console bridge, whose gauge could not be reached (exit $rc)" ;;
      esac
    fi
    (( SECONDS < deadline )) || break
    sleep "$HOLD_POLL_SECONDS"
  done
  hold_lease_release
  return 1
}
# --- end save-hold lock ---
{{- end -}}
