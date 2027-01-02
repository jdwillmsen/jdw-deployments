#!/usr/bin/env bash
# Renders the crew-lab chart and checks the crew units: one Deployment, Service
# and PVC per unit, a shared task token, a kit chest to rearm from,
# the squad role and squad carried on the warriors' pods only, the lab-only
# mender and builder with no squad and no standing work, and a total CPU
# limit that leaves the namespace quota headroom for the backup and recovery
# CronJobs.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/crew-lab"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template crew-lab "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" > "$work/rendered.yaml"

python3 - "$work/rendered.yaml" <<'PY' || fail "the crew units are not rendered as expected"
import json, sys, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]

def of(kind):
    return [d for d in docs if d.get("kind") == kind]

# The lab server's own StatefulSet/Service carry no crew label.
crew = lambda kind: [d for d in of(kind)
                     if d["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "crew"]

want = {"crew-01": "Agate", "crew-02": "Basalt", "crew-03": "Cobble", "crew-04": "Dusty", "crew-05": "Ember", "crew-06": "Flint", "crew-07": "Gravel", "crew-08": "Hazel", "crew-09": "Ingot", "crew-10": "Jasper", "crew-11": "Kettle", "crew-12": "Loam", "crew-13": "Marble", "crew-14": "Nugget", "crew-15": "Onyx", "crew-16": "Pebble", "crew-17": "Quartz", "crew-18": "Rusty", "crew-19": "Slate", "crew-20": "Tinder", "crew-21": "Umber", "crew-22": "Vein", "crew-24": "Xeno", "crew-25": "Yarrow", "crew-26": "Zinc"}
# The squad members and the role each carries inside it; warriors only.
squads = {"crew-18": "vanguard", "crew-19": "striker", "crew-20": "ranger", "crew-24": "vanguard", "crew-25": "striker", "crew-26": "ranger"}
# Lab-only units: crew refuses them without CREW_LAB and they never join a squad.
lab_units = {"crew-21": "mender", "crew-22": "builder"}
own_claim = {"crew-01", "crew-02", "crew-03"}
roles = {"miner", "chopper", "hauler", "shaft"}

# Only the units step back when room is short; the game server keeps its place.
for d in docs:
    if d.get("kind") in ("Deployment", "StatefulSet"):
        low = d["spec"]["template"]["spec"].get("priorityClassName") == "tenant-low"
        unit = d["metadata"]["name"] in want or d["metadata"]["name"] in ("crew-23", "crew-27")
        assert low == unit, f"{d['metadata']['name']}: tenant-low is {low}"

# Units on another server (templates/_helpers.tpl, crew.onLab): a person's
# account on fwb-seed, held at 0 replicas until the owner tests it. They get a
# Deployment and a Service like any unit but none of the lab's wiring.
other = {"crew-23": "fwb-afk-bot-2"}
# Idle-mode units, stand-ins for an FWB AFK bot: no worker wiring at all.
idle = {"crew-27": "Amber"}

all_deps = {d["metadata"]["name"]: d for d in crew("Deployment")}
assert sorted(all_deps) == sorted(want | other | idle), f"deployments: {sorted(all_deps)}"
assert sorted(d["metadata"]["name"] for d in crew("Service")) == sorted(want | other | idle)
deps = {k: v for k, v in all_deps.items() if k in want}
# The namespace caps claims at 20, so units past the third share one.
assert sorted(d["metadata"]["name"] for d in crew("PersistentVolumeClaim")) == sorted(own_claim | {"crew-shared"})

def env(dep):
    c = dep["spec"]["template"]["spec"]["containers"][0]
    return {e["name"]: e for e in c["env"]}

chests = set()
for uid, name in want.items():
    dep = deps[uid]
    e = env(dep)
    assert e["MC_USERNAME"]["value"] == name, (uid, e["MC_USERNAME"])
    assert len(name) <= 16
    assert e["CREW_ID"]["value"] == uid, (uid, e["CREW_ID"])
    assert dep["spec"]["strategy"]["type"] == "Recreate", uid
    assert dep["spec"]["selector"]["matchLabels"] == {"app": uid}, uid
    assert dep["spec"]["template"]["metadata"]["labels"]["app"] == uid, uid
    claim = dep["spec"]["template"]["spec"]["volumes"][0]["persistentVolumeClaim"]["claimName"]
    assert claim == (uid if uid in own_claim else "crew-shared"), (uid, claim)
    assert e["CAMERA_ATLAS_DIR"]["value"] == "/data/atlas", uid
    if uid not in squads:
        assert not e["MC_HOST"]["value"].startswith("http"), (uid, e["MC_HOST"])
        assert e["MC_PORT"]["value"] == "31136" and e["MC_OFFLINE"]["value"] == "true", (uid, e["MC_PORT"], e["MC_OFFLINE"])
    if uid not in own_claim:
        assert e["AUTH_CACHE_DIR"]["value"] == f"/data/{uid}/auth", uid
    if uid in squads:
        # A warrior fights, it does not work: no idle plan on the pod, and the
        # squad env carries the in-squad role, not the yard role.
        assert "WORK_PLAN" not in e, (uid, "warriors must have no WORK_PLAN")
        assert e["CREW_ROLE"]["value"] == squads[uid], (uid, e["CREW_ROLE"])
        assert e["CREW_SQUAD"]["value"] == ("lab-alpha" if uid <= "crew-20" else "lab-bravo"), (uid, e["CREW_SQUAD"])
        # The warriors join the NetherNet listener signed in; that server
        # turns an unsigned player away at the transport.
        assert e["MC_HOST"]["value"] == "http://192.168.1.163", (uid, e["MC_HOST"])
        assert e["MC_PORT"]["value"] == "31137", (uid, e["MC_PORT"])
        assert e["MC_OFFLINE"]["value"] == "false", (uid, e["MC_OFFLINE"])
        # A lab squad's warriors read the training switch from the mounted
        # ConfigMap, and no other unit gets the variable or the mount.
        assert e["TACTICS_CONTROL_DIR"]["value"] == "/etc/crew-tactics-control", (uid, e.get("TACTICS_CONTROL_DIR"))
        spec = dep["spec"]["template"]["spec"]
        assert {"name": "tactics-control", "configMap": {"name": "crew-tactics-control"}} in spec["volumes"], uid
        assert {"name": "tactics-control", "mountPath": "/etc/crew-tactics-control", "readOnly": True} in spec["containers"][0]["volumeMounts"], uid
    elif uid in lab_units:
        assert e["CREW_ROLE"]["value"] == lab_units[uid], (uid, e["CREW_ROLE"])
        assert e["CREW_LAB"]["value"] == "true", (uid, e["CREW_LAB"])
        assert "WORK_PLAN" not in e and "CREW_SQUAD" not in e, (uid, sorted(e))
        # The outfit follows CREW_UNIT_ROLE, so a lab unit needs it too.
        assert e["CREW_UNIT_ROLE"]["value"] == lab_units[uid], (uid, e.get("CREW_UNIT_ROLE"))
        assert claim == "crew-shared", uid
    else:
        assert "TACTICS_CONTROL_DIR" not in e, (uid, "only lab-squad warriors read the training switch")
        assert all(v["name"] != "tactics-control" for v in dep["spec"]["template"]["spec"]["volumes"]), uid
        assert "CREW_ROLE" not in e and "CREW_SQUAD" not in e and "CREW_LAB" not in e, uid
        plan = json.loads(e["WORK_PLAN"]["value"])
        assert 1 <= len(plan) <= 8, (uid, plan)
        mine = {json.dumps(c, sort_keys=True) for t in plan for c in [t.get("chest")] + [t.get("to")] + (t.get("from") or []) if c}
        assert not (mine & chests), f"{uid} shares a chest with another unit"
        chests |= mine
    assert int(e["JOIN_DELAY_S"]["value"] if "JOIN_DELAY_S" in e else 0) == (int(uid[5:]) - 1) * 6, uid
    ref = e["TASKS_TOKEN"]["valueFrom"]["secretKeyRef"]
    assert ref["name"] == "crew-tasks" and ref.get("optional") is True, (uid, ref)
    x, y, z = (int(v) for v in e["KIT_CHEST"]["value"].split(","))
    assert 1 <= int(e["KIT_FOOD"]["value"]) <= 64, (uid, e["KIT_FOOD"])
    # Gear visits are off but for the one builder that opts in.
    assert e.get("KIT_GEAR", {}).get("value") == ("true" if uid == "crew-22" else None), (uid, e.get("KIT_GEAR"))

for svc in crew("Service"):
    assert svc["spec"]["selector"] == {"app": svc["metadata"]["name"]}

def milli(v):
    return int(v[:-1]) if v.endswith("m") else int(float(v) * 1000)

total = sum(milli(d["spec"]["template"]["spec"]["containers"][0]["resources"]["limits"]["cpu"])
            for d in deps.values())
# 25 lab units at 50m; the namespace sum is worked out in values.yaml.
assert total <= 1250, f"crew limits.cpu totals {total}m, want <= 1250m"
mem = sum(int(d["spec"]["template"]["spec"]["containers"][0]["resources"]["limits"]["memory"][:-2]) for d in deps.values())
assert mem <= 25 * 512, f"crew limits.memory totals {mem}Mi, want <= 12800Mi"
# Go's soft limit does nothing unless it sits under the one the kernel enforces.
for name, d in deps.items():
    c = d["spec"]["template"]["spec"]["containers"][0]
    soft = [e["value"] for e in c["env"] if e["name"] == "GOMEMLIMIT"]
    assert soft and int(soft[0][:-3]) < int(c["resources"]["limits"]["memory"][:-2]), f"{name}: GOMEMLIMIT {soft}"
assert len(chests) >= len(want) - len(squads) - len(lab_units)

def senv(dep):
    c = dep["spec"]["template"]["spec"]["containers"][0]
    return {e["name"]: e.get("value") for e in c["env"]}

# Chest sharing is per unit: two haulers, each protecting its own amount.
sharing = {uid: (senv(d).get("CREW_SHARED_CHESTS"), senv(d).get("CREW_PROTECT"))
           for uid, d in all_deps.items()
           if {"CREW_SHARED_CHESTS", "CREW_PROTECT"} & senv(d).keys()}
assert sharing == {"crew-10": ("true", "brick=16"), "crew-14": ("true", "brick=8")}, sharing

# Every lab unit has a home: a work yard's is where the pack puts the unit, a
# mender's the arena floor, and everyone else's the hub spawn it joins at.
homes = {uid: senv(deps[uid])["HOME_POS"] for uid in deps}
remembering = {uid: senv(d)["MEMORY_FILE"] for uid, d in all_deps.items() if "MEMORY_FILE" in senv(d)}
assert remembering == {"crew-17": "/data/crew-17/memory.json"}, remembering
q = senv(deps["crew-17"])
assert q["RECOVER_DROPS"] == "true" and "KIT_GEAR" not in q, q
goal, chop = json.loads(q["WORK_PLAN"])
assert goal["template"] == "withdraw" and goal["hold"] == {"item": "bread", "count": 16}, goal
assert "hold" not in chop and chop["template"] == "gather_and_deposit", chop
# The plan is written out, so it must stay on the unit's own food chest.
assert q["FOOD_CHEST"] == ",".join(str(goal["chest"][k]) for k in "xyz"), (q["FOOD_CHEST"], goal)
assert homes["crew-01"] == "305,64,-494" and homes["crew-07"] == "337,64,-462", homes
assert homes["crew-18"] == homes["crew-22"] == "0,64,-400", homes
assert homes["crew-21"] == "-300,64,-758", homes
assert len({homes[u] for u in deps if u not in squads | lab_units}) == 17, "one yard, one home"

for uid, name in idle.items():
    e = senv(all_deps[uid])
    assert e["CREW_MODE"] == "idle" and e["MC_USERNAME"] == name, (uid, e)
    # crew refuses these in idle mode and would crash-loop.
    for worker in ("CONTROL_URL", "TASKS_TOKEN", "WORK_PLAN", "CREW_ROLE", "CREW_SQUAD", "CREW_LAB", "KIT_CHEST", "HOME_POS"):
        assert worker not in e, (uid, worker)
    assert e["PRESENCE_URL"] == "http://presence-stub:8090" and e["PRESENCE_ACTOR_ID"] == uid, e

for uid, name in other.items():
    dep = all_deps[uid]
    e = senv(dep)
    assert dep["spec"]["replicas"] == 1, "crew-23 is switched on"
    assert e["CAMERA_ENABLED"] == "false", "the public console must not show another server's players"
    assert e["MC_USERNAME"] == name and e["CREW_ID"] == uid
    assert e["MC_HOST"] == "http://192.168.1.163" and e["MC_PORT"] == "31301" and e["MC_OFFLINE"] == "false", e
    assert e["AUTH_CACHE_DIR"] == f"/data/{uid}/auth"
    # Lab coordinates and lab wiring: none of it belongs on another world.
    for lab_only in ("JOIN_DELAY_S", "CREW_LAB", "CREW_ROLE", "CREW_SQUAD"):
        assert lab_only not in e, (uid, lab_only)
    assert e["CREW_UNIT_ROLE"] == "chopper", e
    assert e["INV_MANAGE"] == "true" and e["NIGHT_SHELTER"] == "true" and e["HOME_POS"] == "114,69,331", e
    assert e["KIT_CHEST"] != "3,64,-403", "must be its own chest, not the lab's"
    plan = json.loads(e["WORK_PLAN"])
    assert [t["template"] for t in plan] == ["use_bed", "gather_and_deposit", "gather_and_deposit", "withdraw", "plant_trees"], plan
    chest = {"x": 112, "y": 69, "z": 330}
    assert plan[0]["block"] == {"x": 115, "y": 69, "z": 330} and plan[1]["item"] == "oak_log" and plan[1]["chest"] == chest, plan
    assert plan[2]["item"] == "oak_sapling" and plan[2]["chest"] == chest, plan
    assert plan[3]["chest"] == chest and plan[3]["items"] == {"oak_sapling": 4}, plan
    assert plan[1]["search"] == plan[2]["search"], "one search box for logs and saplings"
    lo, hi = plan[1]["search"]["min"], plan[1]["search"]["max"]
    assert all(isinstance(v, int) for v in (*lo.values(), *hi.values())), "y must reach the plan as a number key"
    assert all(hi[k] - lo[k] < 400 and -500 <= lo[k] and hi[k] <= 499 for k in "xz"), "search box must fit the template limits"
    g = plan[4]["area"]
    assert all(g["max"][k] - g["min"][k] < 64 for k in "xyz"), "grove span"
    assert e["KIT_CHEST"] == "114,69,331" and e["KIT_GEAR"] == "true" and e["RECOVER_DROPS"] == "true", e
    # Its server's protocol is not the lab's, so it keeps the plain image.
    img = dep["spec"]["template"]["spec"]["containers"][0]["image"]
    assert img == "ghcr.io/jdwillmsen/minecraft-crew:1.91.0", img
    # Every lab unit, the idle one included, runs the one lab image.
    lab_images = {od["spec"]["template"]["spec"]["containers"][0]["image"]
                  for oid, od in all_deps.items() if oid != uid}
    assert len(lab_images) == 1, lab_images
    assert lab_images.pop().startswith("ghcr.io/jdwillmsen/minecraft-crew-raknet:"), "lab image"
    # The lab's unit-kit pack, rebuild job and gate must not name it: they
    # would restart the lab or skip a real player. crew-control's roster and
    # registry list it once it runs, so those are expected.
    for d in docs:
        if d["metadata"]["name"] not in (uid, "crew-control", "crew-registry"):
            assert name not in json.dumps(d), (name, d["kind"], d["metadata"]["name"])

# A unit whose first lookups stall must get minutes to answer /healthz once
# before liveness may restart it.
for uid, dep in deps.items():
    c = dep["spec"]["template"]["spec"]["containers"][0]
    sp = c["startupProbe"]
    assert sp["httpGet"]["path"] == "/healthz", uid
    assert sp["periodSeconds"] * sp["failureThreshold"] >= 300, uid
PY

# The two lab units use the shared claim, so they add no PVC.
# (Asserted above: the claims are exactly crew-01..03 and crew-shared.)

# A role no template knows fails the render and names every valid role; a lab
# unit given a squad fails too, and so does a mender with no home.
for bad in "role=healer" "squad=alpha"; do
  if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
      -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" --set "crew.units[20].$bad" > "$work/bad.yaml" 2> "$work/bad.err"; then
    fail "crew-21 with $bad rendered"
  fi
done
helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
  --set crew.units[20].role=healer > /dev/null 2> "$work/bad.err" || true
grep -q "miner, chopper, hauler, shaft, warrior, mender, builder" "$work/bad.err" \
  || fail "an unknown role did not list the valid roles: $(cat "$work/bad.err")"
if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
    --set crew.menderHome=null > "$work/bad.yaml" 2> "$work/bad.err"; then
  fail "a mender with no home rendered"
fi
grep -q "needs a home" "$work/bad.err" || fail "a homeless mender failed without saying so: $(cat "$work/bad.err")"
# A home inside the hub sphere would be teleported again every cycle.
if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
    --set crew.menderHome.x=0 --set crew.menderHome.y=64 --set crew.menderHome.z=-300 > "$work/bad.yaml" 2> "$work/bad.err"; then
  fail "a mender home inside the hub sphere rendered"
fi
grep -q "within 200 blocks of the hub spawn" "$work/bad.err" || fail "a hub-sphere home failed without saying so: $(cat "$work/bad.err")"

# crew refuses to start on CREW_PROTECT without sharing, and an idle unit
# takes no turn at a chest. crew.units[9] is crew-10; [25] is the idle crew-27.
for bad in 'crew.units[9].sharedChests=false' 'crew.units[25].sharedChests=true'; do
  if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
      --set "$bad" > "$work/bad.yaml" 2> "$work/bad.err"; then
    fail "$bad rendered"
  fi
  grep -q "sharedChests" "$work/bad.err" || fail "$bad failed without saying why: $(cat "$work/bad.err")"
done

# A unit's replicas can be overridden alone, including to 0. crew-14 is stopped in
# the values.
helm template crew-lab "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" \
  --set crew.units[1].replicas=0 > "$work/scaled.yaml"
python3 - "$work/scaled.yaml" "$chart/values.yaml" <<'PY' || fail "per-unit replicas override is wrong"
import sys, yaml
reps = {d["metadata"]["name"]: d["spec"]["replicas"]
        for d in yaml.safe_load_all(open(sys.argv[1]))
        if d and d.get("kind") == "Deployment" and d["metadata"]["labels"].get("app.kubernetes.io/component") == "crew"}
declared = yaml.safe_load(open(sys.argv[2]))["crew"]["units"]
off = {"crew-02"} | {u["id"] for u in declared if u.get("replicas") == 0}
assert reps == {**{"crew-23": 1, "crew-27": 1}, **{k: (0 if k in off else 1) for k in {"crew-01": "Agate", "crew-02": "Basalt", "crew-03": "Cobble", "crew-04": "Dusty", "crew-05": "Ember", "crew-06": "Flint", "crew-07": "Gravel", "crew-08": "Hazel", "crew-09": "Ingot", "crew-10": "Jasper", "crew-11": "Kettle", "crew-12": "Loam", "crew-13": "Marble", "crew-14": "Nugget", "crew-15": "Onyx", "crew-16": "Pebble", "crew-17": "Quartz", "crew-18": "Rusty", "crew-19": "Slate", "crew-20": "Tinder", "crew-21": "Umber", "crew-22": "Vein", "crew-24": "Xeno", "crew-25": "Yarrow", "crew-26": "Zinc"}}}, reps
PY

# The pack dresses warriors and sheds their pickups, so a gear visit would fight it.
if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
    --set crew.units[17].kitGear=true > "$work/bad.yaml" 2> "$work/bad.err"; then
  fail "a warrior with kitGear rendered"
fi
grep -q "a warrior takes no kitGear" "$work/bad.err" || fail "a warrior's kitGear failed without saying so: $(cat "$work/bad.err")"

# A learned home with nowhere to keep it would leave the unit homeless.
if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
    --set crew.units[0].learnedHome=true > "$work/bad.yaml" 2> "$work/bad.err"; then
  fail "learnedHome without memory rendered"
fi
grep -q "learnedHome needs memory" "$work/bad.err" || fail "learnedHome failed without saying so: $(cat "$work/bad.err")"

# A unit on another server has to name its image, and a lab unit's home has one
# key: the other would set HOME_POS a second time.
if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
    -f "$chart/values-fwb-seed-unit.yaml" --set crew.fwbSeedUnits[0].imageTag=null > "$work/bad.yaml" 2> "$work/bad.err"; then
  fail "a unit on another server with no imageTag rendered"
fi
grep -q "needs its own imageTag" "$work/bad.err" || fail "a missing imageTag failed without saying so: $(cat "$work/bad.err")"
if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
    --set-string 'crew.units[0].survival.homePos=1\,64\,1' > "$work/bad.yaml" 2> "$work/bad.err"; then
  fail "a lab unit with survival.homePos rendered"
fi
grep -q "set HOME_POS twice" "$work/bad.err" || fail "survival.homePos failed without saying so: $(cat "$work/bad.err")"

# A lab crew bump restarts every unit at once, so Renovate must neither merge
# nor propose one.
python3 - "$here/renovate.json" <<'PY' || fail "Renovate can update the lab's crew image"
import json, re, sys

def glob(pattern):
    out, i, depth = "", 0, 0
    while i < len(pattern):
        c = pattern[i]
        if pattern[i:i + 2] == "**":
            out, i = out + ".*", i + 2
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
        out += {"*": "[^/]*", "?": "[^/]", "{": "(?:", "}": ")", "[": "[", "]": "]",
                ",": "|" if depth else ","}.get(c, re.escape(c))
        i += 1
    return out

# Renovate's string patterns: an exact name, a glob, /regex/, and ! to negate.
def one(pattern, value):
    if pattern == "*":
        return True
    regex = re.fullmatch(r"/(.*)/(i?)", pattern)
    if regex:
        return re.search(regex[1], value, re.I if regex[2] else 0) is not None
    return re.fullmatch(glob(pattern), value, re.I) is not None

def matches(patterns, value):
    yes = [p for p in patterns if not p.startswith("!")]
    no = [p[1:] for p in patterns if p.startswith("!")]
    return (not yes or any(one(p, value) for p in yes)) and not any(one(p, value) for p in no)

def effective(rules, update):
    result = {"enabled": True, "automerge": False}
    for rule in rules:
        wanted = [k for k in rule if k.startswith(("match", "exclude"))]
        unknown = [k for k in wanted if k not in update]
        assert not unknown, f"teach this test the matcher(s) {unknown}"
        if all(matches(rule[k], update[k]) for k in wanted):
            result.update({k: rule[k] for k in result if k in rule})
    return result

rules = json.load(open(sys.argv[1]))["packageRules"]
for name in ("ghcr.io/jdwillmsen/minecraft-crew", "ghcr.io/jdwillmsen/minecraft-crew-raknet"):
    for kind in ("major", "minor", "patch", "digest", "pin"):
        got = effective(rules, {
            "matchPackageNames": name, "matchDepNames": name,
            "matchFileNames": "charts/crew-lab/values.yaml", "matchUpdateTypes": kind,
            "matchManagers": "helm-values", "matchDatasources": "docker"})
        assert not got["enabled"], f"{name}: a {kind} update is proposed for the lab"
        if name.endswith("-raknet"):
            assert not got["automerge"], f"{name}: a {kind} update would automerge"
PY

echo "PASS: crew units render as expected"
