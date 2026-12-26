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
if args[0] == "get" and args[1] == "pods":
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
    assert (name in state["secret"]) == (args[0] == "replace"), (args[0], name)
    obj["metadata"]["resourceVersion"] = "1"
    state["secret"][name] = obj
elif args[:2] == ["rollout", "restart"]:
    if not os.environ.get("FAKE_NO_RESTART"):
        for p in state["pods"]["control"]:
            p["metadata"]["creationTimestamp"] = "2999-01-01T00:00:00Z"
elif args[:2] != ["rollout", "status"]:
    sys.exit("unexpected: %s" % args)
json.dump(state, open(path, "w"))
PY
chmod +x "$work/bin/kubectl"

python3 - "$work/state.json" <<'PY'
import json, sys, yaml
registry = {"worlds": [{"id": "crew-lab"}], "units": [{"id": "crew-01", "world": "crew-lab"}, {"id": "crew-02", "world": "crew-lab"}]}
dep = lambda name: {"spec": {"template": {"spec": {"containers": [{"env": [{"name": name}]}]}}}}
pod = lambda app: {"metadata": {"labels": {"app": app}, "creationTimestamp": "2000-01-01T00:00:00Z"}}
json.dump({
    "configmap": {"crew-registry": {"data": {"registry.yaml": yaml.safe_dump(registry)}}},
    "deployment": {"crew-control": dep("UNIT_KEYS_DIR"), "crew-01": dep("CONTROL_UNIT_TOKEN"), "crew-02": dep("CONTROL_UNIT_TOKEN")},
    "secret": {},
    "pods": {"control": [pod("crew-control")], "crew": [pod("crew-01"), pod("crew-02")]},
}, open(sys.argv[1], "w"))
PY

export FAKE_STATE="$work/state.json" FAKE_ARGS="$work/args"
: >"$work/output"
mkdir "$work/cwd" "$work/home" "$work/tmp"

run() {
  (cd "$work/cwd" && HOME="$work/home" TMPDIR="$work/tmp" PATH="$work/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 "$here/tools/crew-unit-tokens" "$@") >"$work/last" 2>&1 && rc=0 || rc=$?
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
  for pair in "crew-world-keys crew-lab" "crew-unit-tokens crew-01" "crew-unit-tokens crew-02" "crew-trainer-token crew-lab"; do
    # shellcheck disable=SC2086
    value $pair >>"$work/values"
  done
}

run status || fail "status with nothing made"
said "crew-01: no token" || fail "status must show a unit with no token"

run sync && fail "sync without a key must refuse"
FAKE_REFUSE=1 run init && fail "a refused write must fail"
said '\[hidden\]' || fail "a kubectl error must be redacted"

run init || fail "init"
remember
key="$(value crew-world-keys crew-lab)"
[ "${#key}" -eq 64 ] || fail "the key must be 32 random bytes in hex"
want="$(python3 -c 'import hmac,hashlib,sys; k=sys.stdin.read().strip().encode(); print("crew1.crew-lab.crew-01."+hmac.new(k,b"crew-lab/crew-01",hashlib.sha256).hexdigest())' <<<"$key")"
[ "$(value crew-unit-tokens crew-01)" = "$want" ] || fail "crew-01 token is not the key's HMAC"

run init && fail "init must not replace a key"
[ "$(value crew-world-keys crew-lab)" = "$key" ] || fail "init replaced the key"

run rotate || fail "rotate"
remember
[ "$(value crew-world-keys crew-lab.previous)" = "$key" ] || fail "rotate must keep the old key"
[ "$(value crew-world-keys crew-lab)" != "$key" ] || fail "rotate must make a new key"
run rotate && fail "a second rotate would drop a key in use"
run finish && fail "finish must wait for units still on the old token"
said "crew-01, crew-02" || fail "finish must name them"
python3 - "$work/state.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
for p in s["pods"]["crew"]:
    p["metadata"]["creationTimestamp"] = "2999-01-01T00:00:00Z"
json.dump(s, open(sys.argv[1], "w"))
PY
run finish || fail "finish once units restarted"
[ -z "$(value crew-world-keys crew-lab.previous)" ] || fail "finish must drop the old key"

# A controller that did not restart must get no new tokens written past it.
python3 - "$work/state.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
s["pods"]["control"][0]["metadata"]["creationTimestamp"] = "2000-01-01T00:00:00Z"
json.dump(s, open(sys.argv[1], "w"))
PY
held="$(value crew-unit-tokens crew-01)"
FAKE_NO_RESTART=1 run rotate && fail "rotate must stop if crew-control did not restart"
[ "$(value crew-unit-tokens crew-01)" = "$held" ] || fail "tokens written for a controller without the key"
remember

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
