#!/usr/bin/env bash
# Renders the crew-lab chart and checks the unit registry crew-control reads
# from a file. crew-control refuses the whole file on one unknown key, so the
# keys are pinned here, and the pod must not roll when only the file changes.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/crew-lab"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

render() {
  helm template crew-lab "$chart" --namespace jdwillmsen-prd \
    -f "$chart/values.yaml" -f "$chart/values-prd.yaml" "$@"
}

cat > "$work/check.py" <<'PY'
import json, sys, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
values = yaml.safe_load(open(sys.argv[2]))
named = lambda kind, name: next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name)

cm = named("ConfigMap", "crew-registry")
assert cm["metadata"]["namespace"] == "jdwillmsen-prd"
reg = yaml.safe_load(cm["data"]["registry.yaml"])
assert set(reg) == {"worlds", "units"}, set(reg)

ctl = named("Deployment", "crew-control")
pod = ctl["spec"]["template"]["spec"]
c = pod["containers"][0]
env = {e["name"]: e.get("value") for e in c["env"]}

(world,) = reg["worlds"]
assert set(world) == {"id", "name", "kind", "server", "level", "world_db", "kit_rev",
                      "places", "return_place", "visibility", "operators"}, set(world)
assert world["id"] == "crew-lab" and world["kind"] == "lab" and world["level"] == "crew-lab", world
assert world["server"] == {"host": "crew-lab-minecraft-bedrock.jdwillmsen-prd.svc.cluster.local", "port": 31136}, world["server"]
assert world["world_db"] == env["CREW_WORLD_DB"], world["world_db"]
assert world["places"] == json.loads(env["CREW_PLACES"]), "the registry and CREW_PLACES disagree"
assert world["return_place"] in [p["id"] for p in world["places"]], world["return_place"]
assert world["visibility"] == "public"
assert world["operators"] == [o["id"] for o in json.loads(env["CREW_OPERATORS"])], world["operators"]

rev = next(e["value"] for ic in values["minecraft-bedrock"]["initContainers"]
           for e in ic.get("env", []) if e["name"] == "UNIT_KIT_REV")
assert world["kit_rev"] == rev, (world["kit_rev"], rev)

stopped = set(sys.argv[3].split(",")) - {""}
declared = {u["id"]: u for u in values["crew"]["units"]}
units = {u["id"]: u for u in reg["units"]}
assert len(units) == len(reg["units"])
left = {uid for uid, d in declared.items()
        if d.get("retire") and (uid in stopped or d.get("replicas") == 0)}
assert sorted(units) == sorted(set(declared) - left), set(declared) ^ set(units)
for uid, u in units.items():
    d = declared[uid]
    want = {"id": uid, "name": d["name"], "world": "crew-lab", "url": "http://%s:8080" % uid}
    for src, dst in (("role", "role"), ("squad", "squad"), ("squadRole", "squad_role")):
        if src in d:
            want[dst] = d[src]
    if uid in stopped:
        want["stopped"] = True
    if d.get("retire"):
        want["retire"] = True
    assert u == want, (u, want)

# The registry file is the only roster.
assert "CREW_UNITS" not in env
assert ctl["spec"]["replicas"] == 1
assert env["CREW_REGISTRY_FILE"] == "/registry/registry.yaml"
vol = next(v for v in pod["volumes"] if v["name"] == "registry")
assert vol["configMap"] == {"name": "crew-registry"}, vol
mount = next(m for m in c["volumeMounts"] if m["name"] == "registry")
# A subPath mount never updates, so the directory is mounted.
assert mount == {"name": "registry", "mountPath": "/registry", "readOnly": True}, mount
ann = ctl["spec"]["template"]["metadata"].get("annotations") or {}
assert not [k for k in ann if k.startswith("checksum/")], ann

for uid in declared:
    ue = {e["name"]: e.get("value") for e in named("Deployment", uid)["spec"]["template"]["spec"]["containers"][0]["env"]}
    assert ue.get("CREW_KIT_REV") == rev, (uid, ue.get("CREW_KIT_REV"))
PY

check() { python3 "$work/check.py" "$1" "$chart/values.yaml" "${2:-}"; }

render > "$work/prd.yaml"
check "$work/prd.yaml" crew-14 || fail "the registry is not rendered as expected"

# A stopped unit stays declared, marked: leaving the file would retire it.
render --set 'crew.units[1].replicas=0' > "$work/stopped.yaml"
check "$work/stopped.yaml" crew-02,crew-14 || fail "a stopped unit left the registry"

# Stopping one unit changes the file, not crew-control's pod.
python3 - "$work/prd.yaml" "$work/stopped.yaml" <<'PY' || fail "stopping a unit rolls crew-control"
import sys, yaml
def spec(path):
    return next(d for d in yaml.safe_load_all(open(path))
                if d and d["kind"] == "Deployment" and d["metadata"]["name"] == "crew-control")["spec"]
assert spec(sys.argv[1]) == spec(sys.argv[2])
PY

# A change to the file alone must not change crew-control's pod.
render --set 'crew.units[0].role=chopper' --set crew.world.visibility=operators > "$work/edit.yaml"
python3 - "$work/prd.yaml" "$work/edit.yaml" <<'PY' || fail "a registry-only change rolls crew-control"
import sys, yaml
def parts(path):
    docs = [d for d in yaml.safe_load_all(open(path)) if d]
    named = lambda kind, name: next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name)
    return named("Deployment", "crew-control")["spec"], named("ConfigMap", "crew-registry")["data"]
(before, was), (after, now) = parts(sys.argv[1]), parts(sys.argv[2])
assert was != now, "the edit did not reach the registry"
assert before == after
PY

# A unit on another server is not on the lab's unit-kit pack, so it has no
# revision to report.
render -f "$chart/values-fwb-seed-unit.yaml" > "$work/seed.yaml"
python3 - "$work/seed.yaml" <<'PY' || fail "a unit off the lab was given the lab's kit revision"
import sys, yaml
dep = next(d for d in yaml.safe_load_all(open(sys.argv[1]))
           if d and d["kind"] == "Deployment" and d["metadata"]["name"] == "crew-23")
assert "CREW_KIT_REV" not in [e["name"] for e in dep["spec"]["template"]["spec"]["containers"][0]["env"]]
PY

# retire reaches the file only when true, and changes nothing else in the release.
render --set 'crew.units[1].retire=false' > "$work/kept.yaml"
render --set 'crew.units[1].retire=true' > "$work/retire.yaml"
python3 - "$work/prd.yaml" "$work/kept.yaml" "$work/retire.yaml" <<'PY' || fail "retire is not rendered as expected"
import sys, yaml
def load(path):
    docs = {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(path)) if d}
    reg = yaml.safe_load(docs.pop(("ConfigMap", "crew-registry"))["data"]["registry.yaml"])
    return docs, {u["id"]: u for u in reg["units"]}
(base, was), (kept, off), (got, now) = map(load, sys.argv[1:])
assert base == kept == got, "retire changed something besides the registry"
assert off == was and "retire" not in off["crew-02"], off["crew-02"]
assert now == {**was, "crew-02": {**was["crew-02"], "retire": True}}, now["crew-02"]
PY

# Retired and with no pod, a unit has left: out of the file, its Deployment kept.
render --set 'crew.units[1].retire=true' --set 'crew.units[1].replicas=0' > "$work/left.yaml"
python3 - "$work/prd.yaml" "$work/left.yaml" <<'PY' || fail "a retired unit with no pod did not just leave the registry"
import sys, yaml
def load(path):
    docs = {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(path)) if d}
    reg = yaml.safe_load(docs.pop(("ConfigMap", "crew-registry"))["data"]["registry.yaml"])
    return docs, {u["id"]: u for u in reg["units"]}
(base, was), (got, now) = map(load, sys.argv[1:])
assert now == {k: v for k, v in was.items() if k != "crew-02"}, sorted(set(was) ^ set(now))
dep = ("Deployment", "crew-02")
assert got[dep]["spec"].pop("replicas") == 0 and base[dep]["spec"].pop("replicas") == 1
assert base == got, [k for k in base if base[k] != got.get(k)]
PY

# A unit that cannot drain safely is refused.
refused() {
  local why="$1"; shift
  if render "$@" > /dev/null 2> "$work/err"; then fail "rendered: $why"; fi
  grep -q "$why" "$work/err" || fail "refused for another reason than: $why"
}
refused "retire is refused on an idle unit" --set 'crew.units[25].retire=true'
refused "retire is refused on a unit on another server" \
  -f "$chart/values-fwb-seed-unit.yaml" --set 'crew.fwbSeedUnits[0].retire=true'
refused "retire must be true or false" --set-string 'crew.units[1].retire=false'

# crew-control refuses the whole file for a return place it does not list.
if render --set crew.world.returnPlace=nowhere > /dev/null 2>&1; then
  fail "a return place that is not one of the places rendered"
fi

render --set crew.control.enabled=false > "$work/off.yaml"
grep -q 'name: crew-registry' "$work/off.yaml" && fail "the registry renders without crew-control"

echo "PASS: the crew registry renders as expected"
