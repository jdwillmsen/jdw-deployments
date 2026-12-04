#!/usr/bin/env bash
# Prepended to a suite's kubectl shim, so every job that takes the save-hold
# lock (charts/minecraft-fwb/templates/_save-hold.tpl) meets the same fake.
#
# The Lease lives in $STATE_DIR/lease.json and behaves as the API server's
# does where the lock depends on it: create fails if it exists, replace fails
# unless the resourceVersion still matches. FAKE_LEASE_WRITE=fail fails every
# write.
#
# The guard exec reads the bridge's resume gauge inside the server container.
# FAKE_OWED is 0 (default), 1 or unreadable; FAKE_GUARD_RC forces the guard's
# exit code once the gauge reads clear; FAKE_OWED_CALLS=N reports a resume
# owed for the first N guard calls and none after, FAKE_OWED_AFTER=N none for
# the first N and owed after, FAKE_OWED_ON="2 3" owed on exactly those calls.
# An owed answer leaves $STATE_DIR/owed-seen, so a suite's own shim can move
# the pod's state while the caller waits. A clear guard call is
# rewritten to the plain `send-command` exec it ends in, so the suite's own
# shim answers it as before.
lease_file="$STATE_DIR/lease.json"
# Not a kubectl verb: how a suite stages a Lease as another job left it.
#   kubectl __stage_lease <holder> <seconds since renewed> <duration seconds>
if [[ "$1" == __stage_lease ]]; then
  python3 - "$lease_file" "$2" "$3" "$4" <<'PY'
import datetime, json, sys
path, holder, ago, duration = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
stamp = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=ago)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
json.dump({"apiVersion": "coordination.k8s.io/v1", "kind": "Lease",
           "metadata": {"name": "minecraft-fwb-save-hold", "namespace": "test-ns", "resourceVersion": "7"},
           "spec": {"holderIdentity": holder, "leaseDurationSeconds": duration, "acquireTime": stamp, "renewTime": stamp}},
          open(path, "w"))
PY
  exit $?
fi
if [[ "$1 $2" == "get lease" ]]; then
  [[ -f "$lease_file" ]] || { echo 'Error from server (NotFound): leases not found' >&2; exit 1; }
  cat "$lease_file"
  exit 0
fi
if [[ ( "$1" == create || "$1" == replace ) && "$2" == -f ]]; then
  doc="$(cat)"
  if [[ "$doc" != *'"kind": "Lease"'* ]]; then
    # Some other object: handed on to the suite's shim, stdin and all.
    exec < <(printf '%s\n' "$doc")
  else
    [[ "${FAKE_LEASE_WRITE:-ok}" == fail ]] && exit 1
    DOC="$doc" OP="$1" python3 - "$lease_file" <<'PY'
import json, os, sys
path = sys.argv[1]
doc = json.loads(os.environ["DOC"])
assert doc["kind"] == "Lease", doc
cur = json.load(open(path)) if os.path.exists(path) else None
if os.environ["OP"] == "create":
    if cur:
        sys.exit(1)
    rv = 1
else:
    if not cur or doc["metadata"].get("resourceVersion") != cur["metadata"]["resourceVersion"]:
        sys.exit(1)
    rv = int(cur["metadata"]["resourceVersion"]) + 1
doc["metadata"]["resourceVersion"] = str(rv)
json.dump(doc, open(path, "w"))
PY
    exit $?
  fi
fi
if [[ "$1" == exec && "$*" == *mc_console_bridge_snapshot_resume_owed* ]]; then
  n=$(( $(cat "$STATE_DIR/guard-calls" 2>/dev/null || echo 0) + 1 ))
  echo "$n" > "$STATE_DIR/guard-calls"
  owed="${FAKE_OWED:-0}"
  if [[ -n "${FAKE_OWED_CALLS:-}" ]]; then
    owed=0
    (( n <= FAKE_OWED_CALLS )) && owed=1
  fi
  if [[ -n "${FAKE_OWED_AFTER:-}" ]]; then
    owed=1
    (( n <= FAKE_OWED_AFTER )) && owed=0
  fi
  if [[ -n "${FAKE_OWED_ON:-}" ]]; then
    owed=0
    [[ " $FAKE_OWED_ON " == *" $n "* ]] && owed=1
  fi
  case "$owed" in
    1) touch "$STATE_DIR/owed-seen"; exit 75 ;;
    unreadable) exit 76 ;;
  esac
  [[ -n "${FAKE_GUARD_RC:-}" ]] && exit "$FAKE_GUARD_RC"
  # ... -- sh -c <script> guard <port> <command...>
  args=("$@")
  for i in "${!args[@]}"; do [[ "${args[$i]}" == -- ]] && break; done
  cmd=("${args[@]:$((i + 6))}")
  (( ${#cmd[@]} )) || exit 0
  set -- "${args[@]:0:$((i + 1))}" send-command "${cmd[@]}"
fi

