#!/usr/bin/env bash
# Renders the crew-lab chart and checks the unit-kit behaviour pack: valid JSON,
# one gear block per crew unit, the Dota kit, and the init container that
# installs it.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/crew-lab"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

helm template crew-lab "$chart" --namespace jdwillmsen-prd \
  -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" > "$work/rendered.yaml"

for kit in dota lightking; do
  python3 "$here/tools/crew-lab-dota-kit.py" "$work/${kit}_kit.mcstructure" "$kit"
  cmp -s "$work/${kit}_kit.mcstructure" "$chart/files/${kit}_kit.mcstructure" \
    || fail "charts/crew-lab/files/${kit}_kit.mcstructure is stale: rerun tools/crew-lab-dota-kit.py"
done

python3 "$here/tools/crew-lab-kits.py" "$work/kits.tar.gz" "$work/KITS.md"
cmp -s "$work/kits.tar.gz" "$chart/files/kits.tar.gz" \
  || fail "charts/crew-lab/files/kits.tar.gz is stale: rerun tools/crew-lab-kits.py"
cmp -s "$work/KITS.md" "$chart/KITS.md" || fail "charts/crew-lab/KITS.md is stale: rerun tools/crew-lab-kits.py"

want_rev="$(python3 "$here/tools/crew-lab-kit-rev.py")"
grep -qF "value: \"$want_rev\"" "$chart/values.yaml" \
  || fail "UNIT_KIT_REV is stale: run tools/crew-lab-kit-rev.py --write (it should be $want_rev)"

python3 - "$work/rendered.yaml" "$work/dota_kit.mcstructure" "$work/kits.tar.gz" <<'PY' || fail "the unit kit is not rendered as expected"
import base64, sys, json, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cm = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "crew-lab-unit-kit")["data"]

restock = cm["restock.mcfunction"]
manifest = json.loads(cm["manifest.json"])
json.loads(cm["tick.json"])
pack_id = manifest["header"]["uuid"]

equip = cm["equip.mcfunction"]
for name in ('Agate', 'Basalt', 'Cobble', 'Dusty', 'Ember', 'Flint', 'Gravel', 'Hazel', 'Ingot', 'Jasper', 'Kettle', 'Loam', 'Marble', 'Nugget', 'Onyx'):
    assert all(equip.count(f'name="{name}",tag=!crew_draining,hasitem={{item=iron_{p}') == 1 for p in ('sword', 'helmet', 'chestplate', 'leggings', 'boots')), name

# Hard-mode units get no gear but their work tool, and that only where the plot
# tp applies: given in the yard it would replace a tool lost there.
for name, tool in (('Pebble', 'iron_pickaxe'), ('Quartz', 'iron_axe')):
    got = [l.strip() for l in equip.splitlines() if f'name="{name}",tag=!crew_draining,' in l and 'hasitem' in l]
    assert got == [f'execute as @a[name="{name}",tag=!crew_draining,x=0,y=64,z=-400,r=200,hasitem={{item={tool},quantity=0}},tag=!kitted] run replaceitem entity @s slot.hotbar 0 {tool} 1'], (name, got)
    assert f'name="{name}",tag=!crew_draining,x=0,y=64,z=-400,r=200]' in equip, name
    lines = [l.strip() for l in equip.splitlines()]
    grant = next(i for i, l in enumerate(lines) if f'name="{name}",tag=!crew_draining,x=0' in l and 'hasitem' in l)
    tp = next(i for i, l in enumerate(lines) if f'name="{name}",tag=!crew_draining,x=0' in l and ' run tp ' in l)
    assert grant < tp, name

# Hard-mode units are handed no bread: it is stocked in their own first chest,
# which they are told to fetch it from, and in no other unit's.
bread = [l.strip() for l in restock.splitlines() if "bread" in l and "slot.container 25 " in l]
env = {d["metadata"]["name"]: {e["name"]: e.get("value") for e in d["spec"]["template"]["spec"]["containers"][0]["env"]}
       for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"].startswith("crew-")
       and d["spec"]["template"]["spec"]["containers"][0]["name"] == "crew"}
fetches = {k: v["FOOD_CHEST"] for k, v in env.items() if "FOOD_CHEST" in v}
assert sorted(fetches) == ["crew-16", "crew-17"], fetches
assert bread == [f"replaceitem block {c.replace(',', ' ')} slot.container 25 keep bread 16" for _, c in sorted(fetches.items())], (bread, fetches)
assert not any("bread" in l and ('name="Pebble"' in l or 'name="Quartz"' in l) for l in equip.splitlines())

# The squad trades the yard kit for a catalog kit, loaded afresh whenever any
# piece of it is neither worn nor carried (join, death, loss), plus a top-up of
# golden apples. A carried piece that is not worn only gets the wearing step. No
# plain diamond or iron line is left, nothing sends a warrior to its plot, and
# its yard and chest stay unbuilt.
squad_kit = {"Rusty": "vanguard", "Slate": "duelist", "Tinder": "ranger", "Xeno": "vanguard", "Yarrow": "duelist", "Zinc": "ranger"}
armour = [("netherite_helmet", "slot.armor.head"), ("netherite_chestplate", "slot.armor.chest"),
          ("netherite_leggings", "slot.armor.legs"), ("netherite_boots", "slot.armor.feet")]
role_pieces = {"vanguard": [("shield", "slot.weapon.offhand")], "duelist": [],
               "ranger": [("bow", "slot.weapon.mainhand"), ("arrow", "slot.weapon.offhand")]}
for name, role in squad_kit.items():
    got = [l.strip() for l in equip.splitlines() if f'name="{name}"' in l]
    want = [f'scoreboard players add @a[name="{name}",tag=!crew_draining] kitwait 0',
            f'scoreboard players remove @a[name="{name}",tag=!crew_draining,scores={{kitwait=1..}}] kitwait 1']
    def gated(item, slot, have, event, wait):
        sel = (f'@a[name="{name}",tag=!crew_draining,scores={{kitwait=..0}},hasitem=[{{item={item},quantity={have}}},'
               f'{{item={item},location={slot},quantity=0}}]]')
        at = " at @s" if event == "refit" else ""
        return [f'execute as {sel}{at} run scriptevent kits:{event} Legendary {role.title()}',
                f'execute as {sel} run scoreboard players set @s kitwait {wait}']
    for item, slot in armour + [("netherite_sword", "slot.weapon.mainhand")] + role_pieces[role]:
        want += gated(item, slot, "0", "refit", 8)
    for item, slot in armour:
        want += gated(item, slot, "1..", "warrior", 4)
    want.append(f'execute as @a[name="{name}",tag=!crew_draining,scores={{kitwait=..0}}] run scriptevent kits:shed Legendary {role.title()}')
    want += [f'execute as @a[name="{name}",tag=!crew_draining,scores={{kitwait=..0}},hasitem={{item=golden_apple,quantity=0}}] run give @s golden_apple 16',
             f'execute as @a[name="{name}",tag=!crew_draining,scores={{kitwait=..0}},hasitem={{item=golden_apple,quantity=0}}] run scoreboard players set @s kitwait 8']
    assert got == want, (name, got)
    assert f'name="{name}"' not in restock, name
# Every hand-out is gated on the cooldown, so a slow pickup or a full inventory
# cannot hand out a second kit or loop the apples.
assert "objectives add kitwait" in cm["init.mcfunction"]
for l in equip.splitlines():
    if any(f'name="{n}"' in l for n in squad_kit) and ("function kits/" in l or "give @s" in l or "scriptevent" in l):
        assert "kitwait=..0" in l, l
assert "diamond_" not in equip and "replaceitem entity @s slot.weapon.offhand" not in equip

# Menders and builders: creative whenever a unit is not (unless a test has
# tagged it kit_survival), no gear and no yard.
# Only the mender is moved, to the arena home, when it joins near the hub.
for name in ("Umber", "Vein"):
    got = [l.strip() for l in equip.splitlines() if f'name="{name}"' in l]
    want = [f'execute as @a[name="{name}",tag=!crew_draining,m=!creative,tag=!kit_survival] run gamemode creative @s']
    if name == "Umber":
        want.append('execute as @a[name="Umber",tag=!crew_draining,x=0,y=64,z=-400,r=200] run tp @s -300 66 -758')
    assert got == want, (name, got)
    assert f'name="{name}"' not in restock, name

# Yards are kept supplied: every working plot gets two chests, and a working
# unit is sent to its plot (17 units; the six warriors get neither).
assert restock.count("chest [] keep") == 34, restock.count("chest [] keep")
# The mender is sent to its home from the hub too, so 18 tps in all.
assert equip.count("run tp @s") == 18
# A miner's quarry is refilled row by row, skipping rows its unit is in or beside.
assert restock.count("unless entity @a[name=") == 30, restock.count("unless entity @a[name=")
assert "unit_kit/restock" in cm["tick.mcfunction"]
# The kit chest's swords come back once a minute, beside the bread's slot.
for slot in range(18, 26):
    line = f"replaceitem block 3 64 -403 slot.container {slot} iron_sword 1"
    assert restock.count(line) == 1 and line not in equip, slot

# A dead unit keeps its kit and creepers break no blocks: each world rule is set
# once, ever, and then left to whoever changes it by hand. A world that already
# has the first (marker at 1) still gets the second.
tick = [l.strip() for l in cm["tick.mcfunction"].splitlines()]
guard = ["scoreboard players add rules unitkit 0",
         "execute if score rules unitkit matches 0 run gamerule keepinventory true",
         "execute if score rules unitkit matches ..1 run gamerule mobgriefing false",
         "scoreboard players set rules unitkit 2"]
at = tick.index(guard[0])
assert tick[at:at + 4] == guard, tick
assert sum("gamerule" in l for l in tick) == 2

# The Dota kit ships byte-for-byte and the function loads it with its entities.
kit = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "crew-lab-unit-kit")["binaryData"]["dota_kit.mcstructure"]
assert base64.b64decode(kit) == open(sys.argv[2], "rb").read(), "rendered Dota kit differs from the generated one"
for kit in ("dota", "lightking"):
    fn = cm[kit + ".mcfunction"]
    assert f"structure load {kit}_kit ~ ~ ~ 0_degrees none true false" in fn
    assert "armoury" not in fn and "redstone_block" not in fn
    assert "\nscriptevent kits:arrange " + {"dota": "Dota's", "lightking": "Light King's"}[kit] + "\n" in fn
assert any(m["type"] == "script" and m["entry"] == "scripts/main.js" for m in manifest["modules"])
assert "kits:arrange" in cm["main.js"]
assert 'Dotablaze: "dota"' in cm["main.js"] and "function kits/${kit}" in cm["main.js"]
assert "armory" not in cm["tick.mcfunction"] and "armory_clean.mcfunction" not in cm
assert "kits:dog" in cm["main.js"] and "tame(" in cm["main.js"] and "setEquipment(WORN" in cm["main.js"]

sts = next(d for d in docs if d["kind"] == "StatefulSet")["spec"]["template"]["spec"]
init = next(c for c in sts["initContainers"] if c["name"] == "install-unit-kit")
assert pack_id in init["command"][2], "init container registers a different pack id"
assert "armoury" not in init["command"][2] and "armory_clean" not in init["command"][2]
assert "structures/lightking_kit.mcstructure" in init["command"][2] and "functions/kits/lightking.mcfunction" in init["command"][2]
assert "scriptevent kits:dog Cassy" in cm["lightking.mcfunction"] and "wolf_armor" in cm["main.js"]
assert "scriptevent kits:cats" in cm["lightking.mcfunction"] and all(f'name: "{n}"' in cm["main.js"] for n in ("Ollie", "Ellie", "Melly"))
assert "structures/dota_kit.mcstructure" in init["command"][2] and "functions/kits/dota.mcfunction" in init["command"][2]
assert "scripts/main.js" in init["command"][2]
assert "tar -xzf /kit/kits.tar.gz" in init["command"][2]

# The catalog ships whole, every kit function finishes and tags its kit, and
# every roll covers its range exactly.
import io, re, tarfile
binary = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "crew-lab-unit-kit")["binaryData"]
assert base64.b64decode(binary["kits.tar.gz"]) == open(sys.argv[3], "rb").read(), "rendered kit catalog differs"
tar = tarfile.open(sys.argv[3])
names = set(tar.getnames())
assert len([n for n in names if n.startswith("structures/kit_")]) == 72
assert len([n for n in names if n.startswith("structures/mob_")]) == 42
for n in names:
    body = tar.extractfile(n).read()
    m = re.fullmatch(r"functions/kits/(\w+)/t(\d)\.mcfunction", n)
    if m:
        assert f"structures/kit_{m[1]}_t{m[2]}.mcstructure" in names and b"scriptevent kits:arrange" in body and b"tag @s add kitted" in body, n
        # Held before the pieces exist, and only ever lengthening a longer hold.
        assert body.startswith(b"scoreboard players set @s[scores={kitwait=..3}] kitwait 4\n"), n
    m = re.fullmatch(r"functions/mobs/(\w+)/t(\d)\.mcfunction", n)
    if m:
        assert f"structures/mob_{m[1]}_t{m[2]}.mcstructure" in names, n
    if n.endswith(("/roll.mcfunction", "/elite.mcfunction", "/random.mcfunction")):
        lines = body.decode().splitlines()
        top = int(lines[0].split()[-1])
        hit = sorted(int(x) for l in lines[1:] for x in re.search(r"matches (\S+)", l)[1].split(".."))
        assert hit[0] == 1 and hit[-1] == top, n
        for l in lines[1:]:
            assert l.split("run function ")[1] + ".mcfunction" in {x[len("functions/"):] for x in names}, l
assert "scoreboard objectives add kitroll dummy" in cm["init.mcfunction"]
# A kitted unit's gear is left alone, and its supplies never overwrite a slot.
for line in equip.splitlines():
    if "run replaceitem" in line:
        assert "tag=!kitted]" in line, line
    if "tag=kitted]" in line:
        assert "run give @s " in line and any(f"item={x}," in line for x in ("bread", "cobblestone")), line

assert 0 < equip.count("tag=kitted] run give @s bread") == equip.count("tag=!kitted] run replaceitem entity @s slot.hotbar 7 bread")
# Every kit a refit can load ships in the catalog.
for role in set(squad_kit.values()):
    assert f"functions/kits/{role}/t5.mcfunction" in names, role
assert "run function kits/" not in equip
assert 'runCommand(`function kits/${owner.split(" ")[1].toLowerCase()}/t5`)' in cm["main.js"]
assert "MOB_GEAR" in cm["main.js"] and "EquipmentSlot.Head" in cm["main.js"]

# A draining unit is giving its gear up. Every line the pack runs by itself
# either asks for the tag or is a known command on the world, not on a unit.
GUARDED = r'(execute as|scoreboard players (add|remove)) @a\[name="[^"]+",tag=!crew_draining[],]'
WORLD = (
    r"scoreboard objectives add \w+ dummy$",
    r"scoreboard players (add|set) (kit|restock|rules) unitkit \d+$",
    r"execute if score (kit|restock) unitkit matches 40\.\. run function unit_kit/equip$",
    r"execute if score (kit|restock) unitkit matches \S+ run (function unit_kit/restock|scoreboard players set (kit|restock) unitkit 0)$",
    r"execute if score rules unitkit matches \S+ run gamerule (keepinventory true|mobgriefing false)$",
    r"(execute unless entity @a\[[^]]*\] run )?(setblock|fill|replaceitem block|tickingarea) [^@]*$",
)
for name in ("tick.mcfunction", "init.mcfunction", "equip.mcfunction", "restock.mcfunction"):
    for line in cm[name].splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if re.match(GUARDED, line):
            assert len(re.findall(r"@[aepr](?![A-Za-z])", line)) == 1, (name, line)
            continue
        assert any(re.match(w, line) for w in WORLD), (name, line)
# A new event handler or interval in the script is a new way to hand a unit
# something: guard it, then count it here.
assert (cm["main.js"].count(".subscribe("), cm["main.js"].count("system.runInterval(")) == (4, 2)

assert any(v["name"] == "unit-kit" and v["configMap"]["name"] == "crew-lab-unit-kit" for v in sts["volumes"])
PY

# A squadRole outside the three the pack has kits for fails the render, instead
# of calling a function that does not exist.
for role in healer ""; do
  if helm template crew-lab "$chart" --namespace jdwillmsen-prd -f "$chart/values.yaml" \
      -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" --set "crew.units[17].squadRole=$role" > "$work/bad.yaml" 2> "$work/bad.err"; then
    fail "squadRole '$role' rendered"
  fi
  grep -q "squadRole" "$work/bad.err" || fail "squadRole '$role' failed without naming squadRole: $(cat "$work/bad.err")"
done

# The stage-0 mob add-on: both packs ship in the ConfigMap, and the UUIDs the
# init container registers are the ones in their manifests.
python3 - "$work/rendered.yaml" <<'PY' || fail "the stage-0 mob add-on is not rendered as expected"
import base64, io, json, sys, tarfile, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cm = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "crew-lab-unit-kit")
tar = tarfile.open(fileobj=io.BytesIO(base64.b64decode(cm["binaryData"]["lab-mods-stage0.tar.gz"])))
script = next(c for d in docs if d["kind"] == "StatefulSet"
              for c in d["spec"]["template"]["spec"]["initContainers"] if c["name"] == "install-unit-kit")["command"][-1]
for pack in ("behavior_pack", "resource_pack"):
    header = json.load(tar.extractfile(f"{pack}/manifest.json"))["header"]
    assert header["uuid"] in script, pack
    assert f'version: {json.dumps(header["version"])}' in script, pack
PY

# The wildlife packs come from their own image, installed after the unit kit:
# both read-modify-write the world's pack lists, so the order is the contract.
python3 - "$work/rendered.yaml" <<'PY' || fail "the lab-packs init container is not rendered as expected"
import re, sys, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
inits = next(d for d in docs if d["kind"] == "StatefulSet")["spec"]["template"]["spec"]["initContainers"]
names = [c["name"] for c in inits]
assert "install-lab-packs" in names, names
assert names.index("install-lab-packs") > names.index("install-unit-kit"), names
kit = next(c for c in inits if c["name"] == "install-unit-kit")
packs = next(c for c in inits if c["name"] == "install-lab-packs")
assert re.fullmatch(r"ghcr\.io/jdwillmsen/lab-packs:\d+\.\d+\.\d+", packs["image"]), packs["image"]
assert packs["args"] == ["/data/worlds/crew-lab"], packs["args"]
assert "command" not in packs, "the image entrypoint is the installer"
assert packs["securityContext"] == kit["securityContext"] == {
    "allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True, "capabilities": {"drop": ["ALL"]}}
assert [(m["name"], m["mountPath"]) for m in packs["volumeMounts"]] == [("datadir", "/data")], packs["volumeMounts"]

def milli(v):
    return int(v[:-1]) if v.endswith("m") else int(float(v) * 1000)

def mebi(v):
    return int(v[:-2])

for kind in ("requests", "limits"):
    assert mebi(packs["resources"][kind]["memory"]) <= mebi(kit["resources"][kind]["memory"]), kind
    assert milli(packs["resources"][kind]["cpu"]) <= milli(kit["resources"][kind]["cpu"]), kind
PY

# A warrior that picked up another role's kit loses those pieces and nothing
# else, so the next gear check can hand it its own. The script runs here against
# a stand-in for the game API.
python3 - "$work/rendered.yaml" > "$work/main.mjs" <<'PY'
import sys, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cm = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "crew-lab-unit-kit")["data"]
print("""let handler;
const signal = { subscribe() {} };
const world = { afterEvents: { playerSpawn: signal, entitySpawn: signal, playerEmote: signal }, getPlayers: () => [] };
const system = {
  currentTick: 0,
  afterEvents: { scriptEventReceive: { subscribe(f) { handler = f; } } },
  runTimeout: (f) => f(),
  runInterval() {},
};
const EquipmentSlot = { Head: "Head", Chest: "Chest", Legs: "Legs", Feet: "Feet", Body: "Body", Offhand: "Offhand" };""")
print("\n".join(l for l in cm["main.js"].splitlines() if not l.startswith("import ")))
print("""
const item = (nameTag, typeId) => ({ nameTag, typeId });
const slots = [
  item("§6§lLegendary Vanguard Chestplate", "minecraft:netherite_chestplate"),
  item("§6§lLegendary Vanguard Shield", "minecraft:shield"),
  item("§6§lLegendary Duelist Boots", "minecraft:netherite_boots"),
  item(undefined, "minecraft:golden_apple"),
  item("§r§bDota's Sword", "minecraft:netherite_sword"),
];
const worn = {};
const inventory = { size: slots.length, getItem: (i) => slots[i], setItem: (i, v) => (slots[i] = v), swapItems() {} };
const equippable = { getEquipment: (s) => worn[s], setEquipment: (s, v) => (worn[s] = v) };
const player = {
  typeId: "minecraft:player",
  isValid: true,
  hasTag: () => false,
  getComponent: (c) => (c === "inventory" ? { container: inventory } : equippable),
};
handler({ id: "kits:warrior", message: "Legendary Duelist", sourceEntity: player });
const left = slots.filter(Boolean).map((s) => s.typeId.split(":")[1]).join();
if (left !== "golden_apple,netherite_sword" || worn.Feet?.typeId !== "minecraft:netherite_boots") {
  console.error("kept", left, "worn", JSON.stringify(worn));
  process.exit(1);
}

// A warrior in its own kit sheds another kit's gear and a second copy of its
// own; food, arrows, blocks and a person's named sword stay.
const reset = (chest) => {
  slots.splice(0, slots.length,
    item("§6§lLegendary Duelist Sword", "minecraft:netherite_sword"),
    item("§6§lLegendary Duelist Sword", "minecraft:netherite_sword"),
    item("§9Rare Ranger Bow", "minecraft:bow"),
    item("§6§lLegendary Duelist Boots", "minecraft:netherite_boots"),
    item(undefined, "minecraft:golden_carrot"),
    item(undefined, "minecraft:totem_of_undying"),
    item(undefined, "minecraft:stone"),
    item("§r§bDota's Sword", "minecraft:netherite_sword"));
  inventory.size = slots.length;
  for (const k of Object.keys(worn)) delete worn[k];
  worn.Chest = chest;
  worn.Feet = item("§6§lLegendary Duelist Boots", "minecraft:netherite_boots");
  worn.Offhand = item("§6§lLegendary Vanguard Shield", "minecraft:shield");
};
const state = () => slots.filter(Boolean).map((s) => s.typeId.split(":")[1]).join();
reset(item("§6§lLegendary Duelist Chestplate", "minecraft:netherite_chestplate"));
handler({ id: "kits:shed", message: "Legendary Duelist", sourceEntity: player });
if (state() !== "netherite_sword,golden_carrot,totem_of_undying,stone,netherite_sword" || worn.Offhand || !worn.Feet || !worn.Chest) {
  console.error("shed kept", state(), JSON.stringify(worn));
  process.exit(1);
}
reset(item("§6§lLegendary Ranger Chestplate", "minecraft:netherite_chestplate"));
handler({ id: "kits:shed", message: "Legendary Duelist", sourceEntity: player });
if (slots.filter(Boolean).length !== 8 || !worn.Offhand) {
  console.error("shed stripped a kit a run handed out", state());
  process.exit(1);
}

// Arena mobs drop the plain armour and swords they were handed; a warrior in
// its own kit sheds those too, and keeps plain things that are not gear.
reset(item("§6§lLegendary Duelist Chestplate", "minecraft:netherite_chestplate"));
slots.splice(0, slots.length,
  ...["leather_helmet", "leather_chestplate", "leather_leggings", "leather_boots", "chainmail_boots",
      "iron_chestplate", "golden_helmet", "diamond_leggings", "stone_sword", "iron_sword", "diamond_sword",
      "netherite_sword", "iron_axe", "bread", "rotten_flesh", "iron_ingot"].map((t) => item(undefined, `minecraft:${t}`)),
  item("Dota's Cap", "minecraft:leather_helmet"));
inventory.size = slots.length;
handler({ id: "kits:shed", message: "Legendary Duelist", sourceEntity: player });
if (state() !== "netherite_sword,iron_axe,bread,rotten_flesh,iron_ingot,leather_helmet") {
  console.error("shed kept picked-up mob gear", state());
  process.exit(1);
}

// A refit hands over only the lacking pieces and discards the rest of the kit,
// leaving nothing on the ground. Nothing held is touched.
let entities = [];
const dropped = (id, nameTag, typeId) => ({
  id, typeId: "minecraft:item",
  getComponent: () => ({ itemStack: item(nameTag, typeId) }),
  remove() { entities = entities.filter((e) => e !== this); },
});
reset(item("§6§lLegendary Duelist Chestplate", "minecraft:netherite_chestplate"));
entities = [dropped("old", undefined, "minecraft:golden_carrot")];
const given = [];
inventory.addItem = (i) => void given.push(i.typeId.split(":")[1]);
player.location = {};
player.dimension = { getEntities: () => [...entities] };
player.runCommand = () => entities.push(
  dropped("a", "§6§lLegendary Duelist Helmet", "minecraft:netherite_helmet"),
  dropped("b", "§6§lLegendary Duelist Sword", "minecraft:netherite_sword"),
  dropped("c", undefined, "minecraft:golden_carrot"),
  dropped("d", undefined, "minecraft:golden_apple"));
const before = state();
handler({ id: "kits:refit", message: "Legendary Duelist", sourceEntity: player });
// The helmet goes onto its bare slot, the rest of what is lacking into the
// inventory, and nothing of the load stays on the ground.
if (entities.map((e) => e.id).join() !== "old" || given.join() !== "golden_apple" ||
    worn.Head?.typeId !== "minecraft:netherite_helmet" || state() !== before) {
  console.error("refit left", entities.map((e) => e.id), "gave", given, state());
  process.exit(1);
}
// A lower tier gets its own kit back; a netherite kit of another role or a
// higher tier was handed out and stays.
for (const [name, typeId, loads] of [
  ["§9Rare Vanguard Chestplate", "minecraft:iron_chestplate", 1],
  ["§dEpic Duelist Chestplate", "minecraft:diamond_chestplate", 1],
  ["§c§lMythic Duelist Chestplate", "minecraft:netherite_chestplate", 0],
  ["§6§lLegendary Vanguard Chestplate", "minecraft:netherite_chestplate", 0],
]) {
  reset(item(name, typeId));
  let ran = 0;
  player.runCommand = () => void ran++;
  handler({ id: "kits:refit", message: "Legendary Duelist", sourceEntity: player });
  if (ran !== loads) {
    console.error("refit ran", ran, "for", name);
    process.exit(1);
  }
}""")
PY
node "$work/main.mjs" || fail "a warrior does not shed another role's kit"

python3 - "$work/rendered.yaml" > "$work/drain.mjs" <<'PY'
import re, sys, yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
script = next(d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "crew-lab-unit-kit")["data"]["main.js"]
events = sorted(set(re.findall(r'"(kits:\w+)"', script)))
assert len(events) >= 6, events
print("""const handlers = {}, intervals = [], later = [];
const hook = (name) => ({ subscribe(f) { handlers[name] = f; } });
const players = [];
const system = { currentTick: 0, afterEvents: { scriptEventReceive: hook("event") },
  runTimeout: (f) => later.push(f), runInterval: (f) => intervals.push(f) };
const world = { afterEvents: { playerSpawn: hook("spawn"), entitySpawn: hook("entity"), playerEmote: hook("emote") },
  getPlayers: (q) => players.filter((p) => (!q?.name || p.name === q.name) && (q?.tags ?? []).every((t) => p.hasTag(t))) };
const EquipmentSlot = { Head: "Head", Chest: "Chest", Legs: "Legs", Feet: "Feet", Body: "Body", Offhand: "Offhand" };""")
print("\n".join(l for l in script.splitlines() if not l.startswith("import ")))
print("const EVENTS = %s;" % events)
print("""
const fail = (why) => { console.error(why); process.exit(1); };
let touched = [];
const unit = (name) => {
  const tags = new Set();
  const self = { id: name, name, typeId: "minecraft:player", isValid: true, hasTag: (t) => tags.has(t),
    addTag: (t) => tags.add(t), removeTag: (t) => tags.delete(t) };
  const p = new Proxy(self, { get(o, k) { if (k in o) return o[k]; touched.push(String(k)); throw new Error("touched"); } });
  players.push(p);
  return p;
};
const drainTick = (n) => { system.currentTick += n; for (const f of intervals) { try { f(); } catch {} } };
const send = (p, id) => {
  touched = []; later.length = 0;
  try { handlers.event({ id, message: "Legendary Vanguard", sourceEntity: p }); } catch {}
  for (const f of later.splice(0)) { try { f(); } catch {} }
  return touched.length;
};
const [name] = UNITS;
const p = unit(name), person = unit("Somebody");
handlers.emote({ player: person, personaPieceId: DRAIN_EMOTE });
if (person.hasTag("crew_draining")) fail("a person's wave stopped their kit");
handlers.emote({ player: p, personaPieceId: "another" });
if (p.hasTag("crew_draining")) fail("any emote counts");
handlers.emote({ player: p, personaPieceId: DRAIN_EMOTE });
if (!p.hasTag("crew_draining")) fail("a unit's wave did not mark it");
for (const id of EVENTS) if (send(p, id)) fail(id + " reached a draining unit: " + touched);

// A wait that began before the drain gives up too.
p.removeTag("crew_draining");
later.length = 0; touched = [];
handlers.event({ id: "kits:arrange", message: "x", sourceEntity: p });
handlers.event({ id: "kits:warrior", message: "Legendary Vanguard", sourceEntity: p });
handlers.emote({ player: p, personaPieceId: DRAIN_EMOTE });
for (const f of later.splice(0)) f();
if (touched.length) fail("a delayed hand-out reached a draining unit: " + touched);

drainTick(199);
if (!p.hasTag("crew_draining")) fail("stood up again too soon");
drainTick(1);
if (p.hasTag("crew_draining")) fail("still marked 10 s after the last wave");
p.addTag("crew_draining");
drainTick(20); drainTick(200);
if (p.hasTag("crew_draining")) fail("a tag left by a restart never expired");
""")
PY
node "$work/drain.mjs" || fail "the pack does not leave a draining unit alone"
echo "PASS: unit kit renders as expected"
