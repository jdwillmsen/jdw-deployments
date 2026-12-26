#!/usr/bin/env bash
# Checks the unit-token switches of the crew-lab chart, and runs
# tools/crew-unit-tokens against a stand-in kubectl: it must never show a value,
# replace a key unasked, or write a unit a token crew-control cannot yet check.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$here/charts/crew-lab"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

render() {
  helm template crew-lab "$chart" --namespace jdwillmsen-prd \
    -f "$chart/values.yaml" -f "$chart/values-prd.yaml" -f "$chart/values-fwb-seed-unit.yaml" "$@"
}

chart_check='
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
control, units = sys.argv[2] == "true", sys.argv[3] == "true"
deps = {d["metadata"]["name"]: d["spec"]["template"]["spec"] for d in docs if d["kind"] == "Deployment"}

def env(spec):
    return {e["name"]: e for c in spec["containers"] for e in c.get("env", [])}

for v in deps["crew-control"].get("volumes", []):
    if v.get("secret", {}).get("secretName") == "crew-world-keys":
        # A lost Secret must leave the console up, and only its group may read.
        assert v["secret"] == {"secretName": "crew-world-keys", "optional": True, "defaultMode": 288}, v
holders = sorted(n for n, s in deps.items()
                 for v in s.get("volumes", []) if v.get("secret", {}).get("secretName") == "crew-world-keys")
assert holders == (["crew-control"] if control else []), holders
assert ("UNIT_KEYS_DIR" in env(deps["crew-control"])) == control
seen = 0
for name, spec in deps.items():
    e = env(spec)
    text = yaml.safe_dump(spec)
    assert "crew-trainer-token" not in text, name
    if "CONTROL_TOKEN" not in e or not units:
        assert "CONTROL_UNIT_TOKEN" not in e and "crew-unit-tokens" not in text, name
        continue
    seen += 1
    ref = e["CONTROL_UNIT_TOKEN"]["valueFrom"]["secretKeyRef"]
    assert ref == {"name": "crew-unit-tokens", "key": name, "optional": True}, ref
    assert e["CONTROL_TOKEN"]["valueFrom"]["secretKeyRef"]["name"] == "crew-work", name
    # One entry each, never the whole Secret.
    assert text.count("crew-unit-tokens") == 1, name
assert not units or seen > 20, seen
'
for pair in "false false" "true false" "true true"; do
  read -r c u <<<"$pair"
  render --set "crew.control.unitTokens.controller=$c" --set "crew.control.unitTokens.units=$u" >"$work/r.yaml"
  python3 -c "$chart_check" "$work/r.yaml" "$c" "$u" || fail "chart with controller=$c units=$u"
done
render >"$work/r.yaml"
python3 -c "$chart_check" "$work/r.yaml" false false || fail "both switches must default to off"
if render --set crew.control.unitTokens.units=true >/dev/null 2>"$work/err"; then
  fail "units on without crew-control must not render"
fi
grep -q 'needs .controller' "$work/err" || fail "the refusal must say why"

# A kubectl that keeps its objects in one file and records what it was asked.
mkdir "$work/bin"
cat >"$work/bin/kubectl" <<'PY'
#!/usr/bin/env python3
import json, os, sys
path = os.environ["FAKE_STATE"]
state = json.load(open(path))
args = sys.argv[1:]
with open(os.environ["FAKE_ARGS"], "a") as log:
    log.write(" ".join(args) + "\n")
args = args[2:]  # -n <namespace>
if args[0] == "--context":
    assert args[1] == "fake-context", args
    args = args[2:]
if args[:2] == ["config", "current-context"]:
    print("fake-context")
elif args[0] == "get" and args[1] == "pods":
    component = "control" if args[3] == "app=crew-control" else "crew"
    print(json.dumps({"items": state["pods"][component]}))
elif args[0] == "get":
    found = state[args[1]].get(args[2])
    if found:
        print(json.dumps(found))
elif args[0] in ("create", "replace"):
    body = sys.stdin.read()
    if os.environ.get("FAKE_REFUSE"):
        sys.exit("error: the object is invalid: " + body)
    obj = json.loads(body)
    name = obj["metadata"]["name"]
    held = state["secret"].get(name)
    assert (held is not None) == (args[0] == "replace"), (args[0], name)
    # A replace without the version read would overwrite a change made since.
    if held:
        assert obj["metadata"]["resourceVersion"] == held["metadata"]["resourceVersion"], name
    state["rv"] += 1
    obj["metadata"]["resourceVersion"] = str(state["rv"])
    state["secret"][name] = obj
elif args[0] == "annotate":
    if os.environ.get("FAKE_NO_ANNOTATE") == args[2]:
        sys.exit("error: connection refused")
    meta = state["secret"][args[2]]["metadata"]
    key, value = args[4].split("=", 1)
    meta.setdefault("annotations", {})[key] = value
    state["rv"] += 1
    meta["resourceVersion"] = str(state["rv"])
elif args[:2] == ["rollout", "restart"]:
    if not os.environ.get("FAKE_NO_RESTART"):
        state["rv"] += 1
        for p in state["pods"]["control"]:
            p["metadata"]["uid"] = "control-%d" % state["rv"]
elif args[:2] == ["rollout", "status"]:
    if os.environ.get("FAKE_NO_RESTART"):
        sys.exit("error: timed out waiting for the condition")
else:
    sys.exit("unexpected: %s" % args)
json.dump(state, open(path, "w"))
PY
chmod +x "$work/bin/kubectl"

# Edits the stand-in's state with a line of Python over `s`.
edit() {
  python3 -c '
import json, sys, yaml
s = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(s, open(sys.argv[1], "w"))' "$work/state.json" "$1"
}
# The units' pods are replaced, as a restart replaces them.
restart_units() { edit 's["rv"] += 1; [p["metadata"].update(uid="%s-%d" % (p["metadata"]["labels"]["app"], s["rv"])) for p in s["pods"]["crew"]]'; }
# Puts the registry's units in place: "id:world ..."
declare_units() {
  edit "
pairs = [p.split(':') for p in '$1'.split()]
reg = {'worlds': [{'id': w} for w in sorted({w for _, w in pairs})], 'units': [{'id': u, 'world': w} for u, w in pairs]}
s['configmap'] = {'crew-registry': {'data': {'registry.yaml': yaml.safe_dump(reg)}}}"
}

python3 - "$work/state.json" <<'PY'
import json, sys
dep = lambda name: {"spec": {"template": {"spec": {"containers": [{"env": [{"name": name}]}]}}}}
pod = lambda app: {"metadata": {"labels": {"app": app}, "uid": app + "-0"}}
json.dump({
    "rv": 0, "configmap": {},
    "deployment": {"crew-control": dep("UNIT_KEYS_DIR"), "crew-01": dep("CONTROL_UNIT_TOKEN"), "crew-02": dep("CONTROL_UNIT_TOKEN")},
    "secret": {},
    "pods": {"control": [pod("crew-control")], "crew": [pod("crew-01"), pod("crew-02")]},
}, open(sys.argv[1], "w"))
PY

export FAKE_STATE="$work/state.json" FAKE_ARGS="$work/args"
declare_units "crew-01:crew-lab crew-02:crew-lab"
: >"$work/output"
mkdir "$work/cwd" "$work/home" "$work/tmp"

run() {
  (cd "$work/cwd" && HOME="$work/home" TMPDIR="$work/tmp" PATH="$work/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 "$here/tools/crew-unit-tokens" "$@" <<<"${ANSWER-yes}") >"$work/last" 2>&1 && rc=0 || rc=$?
  cat "$work/last" >>"$work/output"
  return "$rc"
}
said() { grep -q -- "$1" "$work/last"; }

# Prints a value held in the stand-in's Secrets, for comparing inside the test.
value() {
  python3 -c '
import base64, json, sys
s = json.load(open(sys.argv[1]))["secret"].get(sys.argv[2], {}).get("data", {})
print(base64.b64decode(s[sys.argv[3]]).decode() if sys.argv[3] in s else "")' "$work/state.json" "$@"
}
: >"$work/values"
remember() {
  for pair in "crew-world-keys crew-lab" "crew-world-keys second" "crew-unit-tokens crew-01" \
    "crew-unit-tokens crew-02" "crew-trainer-token crew-lab"; do
    # shellcheck disable=SC2086
    value $pair >>"$work/values"
  done
}

run status || fail "status with nothing made"
said "crew-01: no token" || fail "status must show a unit with no token"

run sync && fail "sync without a key must refuse"
ANSWER=no run init && fail "init must wait for yes"
said "context fake-context, namespace jdwillmsen-prd" || fail "the target must be named before writing"
[ -z "$(value crew-world-keys crew-lab)" ] || fail "written without confirmation"
FAKE_REFUSE=1 run init && fail "a refused write must fail"
said '\[hidden\]' || fail "a kubectl error must be redacted"

FAKE_NO_RESTART=1 run init && fail "init must stop if crew-control did not restart"
said "then run sync" || fail "an interrupted init must say sync"
remember
edit 'del s["secret"]["crew-world-keys"]'
run init || fail "init"
remember
key="$(value crew-world-keys crew-lab)"
[ "${#key}" -eq 64 ] || fail "the key must be 32 random bytes in hex"

# The same literals crew-control's tests pin, from a key of 64 "a"s.
edit 'import base64; s["secret"]["crew-world-keys"]["data"]["crew-lab"] = base64.b64encode(b"a" * 64).decode()'
run sync || fail "sync"
[ "$(value crew-unit-tokens crew-01)" = "crew1.crew-lab.crew-01.43d5e6509391aa58e582a8389e7f885737192d3b64ed402c95d7d9e1e96bbc7f" ] || fail "unit token is not what crew-control accepts"
[ "$(value crew-trainer-token crew-lab)" = "crew1.crew-lab._trainer.dd39f9aff803294d192d115bc922038fb3171f8a0cb3834c876e720b463889a2" ] || fail "trainer token is not what crew-control accepts"
key="$(value crew-world-keys crew-lab)"

run init && fail "init must not replace a key"
said "run sync" || fail "an interrupted init must be told to sync"
[ "$(value crew-world-keys crew-lab)" = "$key" ] || fail "init replaced the key"

# A second world gets its own key and the first keeps its.
declare_units "crew-01:crew-lab crew-02:crew-lab crew-03:second"
run init || fail "init for a new world"
remember
[ "$(value crew-world-keys crew-lab)" = "$key" ] || fail "init replaced another world's key"
[ -n "$(value crew-world-keys second)" ] || fail "no key for the new world"
declare_units "crew-01:crew-lab crew-02:crew-lab"
run sync || fail "sync after a unit is removed"
[ -z "$(value crew-unit-tokens crew-03)" ] || fail "a removed unit kept its token"

restart_units
run rotate || fail "rotate"
remember
[ "$(value crew-world-keys crew-lab.previous)" = "$key" ] || fail "rotate must keep the old key"
[ "$(value crew-world-keys crew-lab)" != "$key" ] || fail "rotate must make a new key"
run rotate && fail "a second rotate would drop a key in use"
run finish && fail "finish must wait for units still on the old token"
said "crew-01, crew-02" || fail "finish must name them"
run sync || fail "sync during a rotation"
restart_units
run sync || fail "a second sync"
run finish || fail "finish once units restarted, a sync that changes nothing not counting"
[ -z "$(value crew-world-keys crew-lab.previous)" ] || fail "finish must drop the old key"

# Interrupted: the keys are written and crew-control never comes up.
held="$(value crew-unit-tokens crew-01)"
FAKE_NO_RESTART=1 run rotate && fail "rotate must stop if crew-control did not restart"
remember
said "run sync, restart the units, then finish" || fail "an interrupted rotate must say how to go on"
[ "$(value crew-unit-tokens crew-01)" = "$held" ] || fail "tokens written for a controller without the key"
restart_units
run finish && fail "finish would drop the key every unit still uses"
said "no token from the current key for crew-01, crew-02, trainer of crew-lab" || fail "finish must name what is behind"
run rotate && fail "rotate again"
said "run sync, restart the units, then finish" || fail "the refusal must say how to go on"
run sync && fail "sync before crew-control restarted"
edit 's["pods"]["control"][0]["metadata"]["uid"] = "control-fresh"'
run sync || fail "sync once crew-control restarted"
remember
run finish && fail "finish before the units restarted"
restart_units

# Without the token Secret there is nothing to show the units hold the new key.
edit 's["kept"] = s["secret"].pop("crew-unit-tokens")'
run finish && fail "finish with no token Secret"
said "no token from the current key" || fail "a missing token Secret must be why"
edit 's["secret"]["crew-unit-tokens"] = s.pop("kept")'
run finish || fail "finish the interrupted rotation"

# A write cut off before its pods were noted counts every running one as old,
# including pods newer than the write before it.
restart_units
FAKE_NO_ANNOTATE=crew-unit-tokens run rotate && fail "rotate must stop if the record fails"
remember
said "run sync again" || fail "a failed record must say how to go on"
run sync || fail "sync after the failed record"
remember
run finish && fail "finish with no record of which pods are new"
said "crew-01, crew-02" || fail "every unit must count as old"
restart_units

# finish drops the old keys and crew-control never comes back.
FAKE_NO_RESTART=1 run finish && fail "finish must stop if crew-control did not restart"
said "still accepts the old keys" || fail "the old keys are still held until a restart"
[ -z "$(value crew-world-keys crew-lab.previous)" ] || fail "the Secret should have changed"
run status || fail "status"
said "crew-control: not restarted" || fail "status must show the restart owed"
run finish || fail "a repeated finish must complete the restart"
run status || fail "status"
said "crew-control: not restarted" && fail "restart still reported after it happened"
run finish && fail "nothing is left to finish"

# The same when the record of the old keys' write fails.
restart_units
run rotate || fail "rotate once more"
remember
restart_units
FAKE_NO_ANNOTATE=crew-world-keys run finish && fail "finish must stop if the record fails"
said "still accepts the old keys" || fail "a failed record must say the old keys are still held"
run status || fail "status"
said "no record" || fail "status must say it cannot tell"
run finish || fail "a repeated finish must restart crew-control"
said "has not restarted since" || fail "and say why"

# A closed standard input is a refusal, not a crash.
(PATH="$work/bin:$PATH" "$here/tools/crew-unit-tokens" sync <&-) >"$work/last" 2>&1 && fail "sync with no input must refuse"
said "nothing was changed" || fail "a closed input must refuse plainly"
said Traceback && fail "a closed input crashed"

while read -r v; do
  [ -n "$v" ] || continue
  # The hex part alone, which is all of a key and the secret part of a token.
  secret="${v##*.}"
  grep -qF -- "$secret" "$work/output" && fail "a value was printed"
  grep -qF -- "$secret" "$work/args" && fail "a value was passed as an argument"
done <"$work/values"
grep -q ' apply ' "$work/args" && fail "apply would copy values into an annotation"
[ -z "$(find "$work/cwd" "$work/home" "$work/tmp" -type f)" ] || fail "the tool left a file behind"

echo "PASS: crew unit tokens"
