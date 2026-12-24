#!/usr/bin/env bash
# The FWB heartbeat: when it pings, when it stays quiet, and that turning it on
# leaves the server alone. The script is taken from the rendered chart, and both
# the join probe and the ping service are one fake on loopback.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

chart="$here/charts/minecraft-fwb"
render() {
  helm template x "$chart" -f "$chart/values.yaml" -f "$chart/values-prd.yaml" \
    -f "$chart/values-console-bridge.yaml" -f "$chart/values-map-pack.yaml" "$@"
}
render > "$work/off.yaml"
render --set heartbeat.enabled=true > "$work/on.yaml"
if render --set heartbeat.enabled=true --set joinProbe.enabled=false >/dev/null 2>&1; then
  fail "rendered a heartbeat with no join probe to read"
fi

python3 - "$work" <<'PY' || fail "rendered objects"
import sys, yaml

work = sys.argv[1]
def load(name):
    with open("%s/%s" % (work, name)) as handle:
        return {(d["kind"], d["metadata"]["name"]): d
                for d in yaml.safe_load_all(handle) if d}

off, on = load("off.yaml"), load("on.yaml")
assert not [k for k in off if k[1].endswith("-heartbeat")], "off by default"
added = sorted(k[0] for k in set(on) - set(off))
assert added == ["ConfigMap", "Deployment", "ExternalSecret"], added
changed = [k for k in off if off[k] != on[k]]
assert not changed, "enabling changed existing objects: %s" % changed

pod = on[("Deployment", "x-heartbeat")]["spec"]["template"]["spec"]
assert pod["automountServiceAccountToken"] is False
env = {e["name"]: e["value"] for e in pod["containers"][0]["env"]}
assert env["METRICS_URL"] == "http://x-join-probe.default.svc.cluster.local:9103/metrics", env
assert ("Service", "x-join-probe") in on
# The check's Period on the site; a longer gap would alert early.
assert int(env["PING_SECONDS"]) + int(env["CHECK_SECONDS"]) <= 300, env

with open(work + "/heartbeat.py", "w") as handle:
    handle.write(on[("ConfigMap", "x-heartbeat")]["data"]["heartbeat.py"])
PY

PYTHONDONTWRITEBYTECODE=1 python3 - "$work" <<'PY' || fail "behaviour"
import contextlib, http.server, io, os, signal, socket, subprocess, sys, threading, time

work = sys.argv[1]
sys.path.insert(0, work)
import heartbeat

fake = {"metrics": "", "status": 200, "body": "OK"}
pings = []

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            status, body = 200, fake["metrics"]
        else:
            pings.append((self.command, self.path, dict(self.headers)))
            status, body = fake["status"], fake["body"]
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body.encode())

    def log_message(self, *args):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = "http://127.0.0.1:%d" % server.server_address[1]
TOKEN = "not-a-real-token"
url_file = work + "/ping_url"

def address(value):
    with open(url_file, "w") as handle:
        handle.write(value)

def metrics(joinable="1", age=30, now=None):
    now = time.time() if now is None else now
    return ("# HELP mc_joinprobe_joinable x\n"
            "mc_joinprobe_joinable %s\n"
            "mc_joinprobe_last_joinable_timestamp_seconds %r\n" % (joinable, now - age))

logged = []
def run(beat, monotonic):
    before = len(pings)
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        beat.tick(time.time(), monotonic)
    logged.append(out.getvalue())
    return len(pings) - before

def new(metrics_url=base + "/metrics"):
    return heartbeat.Heartbeat(metrics_url, url_file, 180, 240)

def case(name, got, want):
    assert got == want, "%s: %d pings, want %d; %s" % (name, got, want, logged[-1])
    print("ok: " + name)

address(base + "/ping/" + TOKEN + "\n")

fake["metrics"] = metrics()
case("joinable", run(new(), 0), 1)
method, path, headers = pings[-1]
assert method == "GET" and path == "/ping/" + TOKEN
assert "Content-Length" not in headers and headers["User-Agent"] == "heartbeat", headers

fake["metrics"] = metrics(joinable="0")
case("unjoinable", run(new(), 0), 0)

fake["metrics"] = metrics(age=181)
case("stale reading", run(new(), 0), 0)
fake["metrics"] = metrics(age=-600)
case("reading from the future", run(new(), 0), 0)
fake["metrics"] = metrics(age=-30)
case("small clock skew", run(new(), 0), 1)
fake["metrics"] = "mc_joinprobe_joinable 1\n"
case("missing timestamp", run(new(), 0), 0)
fake["metrics"] = "mc_joinprobe_stage 3\n"
case("missing metric", run(new(), 0), 0)
fake["metrics"] = "mc_joinprobe_joinable garbage\n"
case("unreadable value", run(new(), 0), 0)

closed = socket.socket()
closed.bind(("127.0.0.1", 0))
dead = "http://127.0.0.1:%d" % closed.getsockname()[1]
closed.close()
case("join probe down", run(new(dead + "/metrics"), 0), 0)

fake["metrics"] = metrics()
beat = new()
case("first ping", run(beat, 0), 1)
case("not due yet", run(beat, 239), 0)
case("due", run(beat, 240), 1)
fake["metrics"] = metrics(joinable="0")
case("outage", run(beat, 300), 0)
fake["metrics"] = metrics()
case("recovery pings at once", run(beat, 360), 1)

# Every way a ping can fail is retried at the next check, not the next interval.
for name, status, body in (("unknown check", 200, "OK (not found)"),
                           ("rate limited", 200, "OK (rate limited)"),
                           ("server error", 500, "no")):
    fake["status"], fake["body"] = status, body
    beat = new()
    case(name, run(beat, 0), 1)
    assert "ping_failed" in logged[-1], logged[-1]
    case(name + " retried", run(beat, 60), 1)
fake["status"], fake["body"] = 200, "OK"

for name, value in (("unreachable ping service", dead + "/ping/" + TOKEN),
                    ("malformed address", "not-a-url/" + TOKEN),
                    ("control character in address", base + "/ping/ " + TOKEN),
                    ("bad port in address", "https://example.invalid:x/" + TOKEN),
                    ("plain http off this host", "http://example.invalid/" + TOKEN),
                    ("empty secret", "\n")):
    address(value)
    beat = new()
    case(name, run(beat, 0), 0)
    assert "ping_failed" in logged[-1] and beat.pinged_at is None, logged[-1]

os.remove(url_file)
case("secret absent", run(new(), 0), 0)
assert "no ping address is mounted" in logged[-1], logged[-1]

assert TOKEN not in "".join(logged), "the address reached the log"
print("ok: the address is never logged")

# The loop as the pod runs it.
address(base + "/ping/" + TOKEN)
fake["metrics"] = metrics()
before = len(pings)
process = subprocess.Popen(
    [sys.executable, work + "/heartbeat.py"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    env=dict(os.environ, METRICS_URL=base + "/metrics", PING_URL_FILE=url_file,
             MAX_AGE_SECONDS="180", PING_SECONDS="3600", CHECK_SECONDS="1"))
time.sleep(2.5)
process.send_signal(signal.SIGTERM)
output = process.communicate(timeout=10)[0].decode()
assert process.returncode == 0, (process.returncode, output)
assert len(pings) - before == 1 and TOKEN not in output, output
print("ok: loop pings once per interval and stops on SIGTERM")
server.shutdown()
PY

echo "PASS: fwb heartbeat"
