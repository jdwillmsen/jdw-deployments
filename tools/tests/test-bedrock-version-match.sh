#!/usr/bin/env bash
# Fails when a Bedrock server and the agent or bots that join it would speak
# different protocol versions. The server refuses such a client at login, so an
# update to only one side takes the agent and bots offline.
#
# The protocol each of our images speaks is read from the source it was built
# from, at its release tag, so it cannot drift from what the image does.
# Needs the network: both repositories read are public.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

render() { # app name in the Argo CD config, whose values files are what runs
  local chart args=() file f
  mapfile -t f < <(python3 -c '
import sys, yaml
app = next(a for a in yaml.safe_load(open(sys.argv[1]))["apps"] if a["name"] == sys.argv[2])
print(app["chartPath"], *app["valueFiles"], sep="\n")' "$here/argocd/prd/config.yaml" "$1")
  chart="$here/${f[0]}"
  for file in "${f[@]:1}"; do args+=(-f "$chart/$file"); done
  helm template release "$chart" "${args[@]}"
}
render minecraft-fwb-prd > "$work/fwb.yaml"
render crew-lab-prd > "$work/lab.yaml"

python3 - "$work/fwb.yaml" "$work/lab.yaml" <<'PY'
import functools, re, sys, time, urllib.request, yaml

# The protocol each server version speaks, as its join probe reported it on the
# proving grounds. Add a line when a new version has been tried there.
SERVER_PROTOCOL = {"1.26.60.6": 2225, "1.26.71.1": 2259}
# Image name to release tag prefix.
CLIENTS = {"minecraft-server-agent": "agent-v", "minecraft-crew": "crew-v", "minecraft-crew-raknet": "crew-raknet-v",
           "minecraft-afk-bot": "afkbot-v"}
# An image built with a library other than go.mod's names it in this file.
PINS = {"minecraft-crew-raknet": "minecraft/crew/raknet/pins"}


@functools.lru_cache(None)
def fetch(path):
    url = "https://raw.githubusercontent.com/" + path
    for attempt in range(4):
        try:
            return urllib.request.urlopen(url, timeout=10).read().decode()
        except OSError as e:
            error = e
            time.sleep(2 * attempt)
    raise SystemExit(f"FAIL: could not read {url}: {error}")


def client_protocol(name, tag):
    mod = fetch(f"jdwillmsen/gameops/{CLIENTS[name]}{tag}/{PINS.get(name, 'go.mod')}")
    if re.search(r"gophertunnel.*=>", mod):
        raise SystemExit(f"FAIL: {name} {tag} replaces gophertunnel, so its protocol cannot be read from upstream")
    lib = re.search(r"sandertv/gophertunnel[ @](v\S+)", mod)[1]
    info = fetch(f"sandertv/gophertunnel/{lib}/minecraft/protocol/info.go")
    return int(re.search(r"CurrentProtocol\s*=\s*(\d+)", info)[1])


def problems(docs):
    """What stops this world's clients joining it, and how many clients were checked."""
    specs = [d["spec"]["template"]["spec"] for d in docs if d and d["kind"] in ("StatefulSet", "Deployment")]
    boxes = [c for s in specs for c in s.get("containers", [])]
    versions = {e["value"] for c in boxes for e in c.get("env") or [] if e["name"] == "VERSION"}
    if len(versions) != 1:
        return [f"expected one server version, found {sorted(versions)}"], 0
    version = versions.pop()
    want = SERVER_PROTOCOL.get(version)
    if want is None:
        return [f"server version {version} has no known protocol: try it on the proving grounds, then add it here"], 0
    images = {m.groups() for c in boxes if (m := re.fullmatch(r"ghcr\.io/jdwillmsen/([\w-]+):([\w.-]+)(?:@.*)?", c["image"]))
              and m[1] in CLIENTS}
    found = [(name, tag, client_protocol(name, tag)) for name, tag in sorted(images)]
    return [f"{name} {tag} speaks protocol {got}, but server {version} speaks {want}: update them in one change"
            for name, tag, got in found if got != want], len(found)


worlds = [list(yaml.safe_load_all(open(p))) for p in sys.argv[1:]]
bad = False
for path, docs in zip(sys.argv[1:], worlds):
    found, checked = problems(docs)
    if not found and not checked:
        found = ["no agent or bot image found, so nothing was compared"]
    print(path.rsplit("/", 1)[1], found or f"ok, {checked} client images match")
    bad = bad or bool(found)

# The check itself must notice a mismatch: one world's server with the other's clients.
def server_version(docs, version):
    out = yaml.safe_load(yaml.safe_dump([d for d in docs if d]))
    for d in out:
        if d["kind"] == "StatefulSet":
            for c in d["spec"]["template"]["spec"]["containers"]:
                for e in c.get("env") or []:
                    if e["name"] == "VERSION":
                        e["value"] = version
    return out
for docs in worlds:
    passed = {p for v, p in SERVER_PROTOCOL.items() if not problems(server_version(docs, v))[0]}
    if len(passed) > 1 or not problems(server_version(docs, "LATEST"))[0]:
        raise SystemExit(f"FAIL: the check does not catch a mismatched server: passes on protocols {sorted(passed)}")
raise SystemExit("FAIL: a server and its clients speak different versions" if bad else 0)
PY
echo "test-bedrock-version-match: OK"
