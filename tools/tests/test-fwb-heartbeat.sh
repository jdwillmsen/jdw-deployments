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
# Three probe intervals; a much older reading would ping through a stopped probe.
assert 120 <= int(env["MAX_AGE_SECONDS"]) <= 300, env
secret = on[("ExternalSecret", "x-heartbeat")]["spec"]
source = secret["data"][0]["remoteRef"]
assert (source["key"], source["property"]) == ("minecraft-fwb", "healthchecks_ping_url"), source
volumes = {v["name"]: v for v in pod["volumes"]}
mounts = {m["mountPath"]: m["name"] for m in pod["containers"][0]["volumeMounts"]}
directory, key = env["PING_URL_FILE"].rsplit("/", 1)
assert volumes[mounts[directory]]["secret"]["secretName"] == secret["target"]["name"], volumes
assert [d["secretKey"] for d in secret["data"]] == [key], secret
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
        if self.path == "/hang":
            time.sleep(5)
            status, body = 200, "OK"
        elif self.path == "/metrics":
            status, body = 200, fake["metrics"]
        else:
            pings.append((self.command, self.path, dict(self.headers)))
            status, body = fake["status"], fake["body"]
        with contextlib.suppress(OSError):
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
    with open(url_file, "wb" if isinstance(value, bytes) else "w") as handle:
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
fake["metrics"] = metrics(joinable="NaN")
case("joinable is NaN", run(new(), 0), 0)
fake["metrics"] = ("mc_joinprobe_joinable 1\n"
                   "mc_joinprobe_last_joinable_timestamp_seconds NaN\n")
case("timestamp is NaN", run(new(), 0), 0)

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

NOT_HTTPS = "the ping address is empty or not an https URL"
for name, value, reason in (
        ("unreachable ping service", dead + "/ping/" + TOKEN, "URLError"),
        ("malformed address", "not-a-url/" + TOKEN, NOT_HTTPS),
        ("control character in address", base + "/ping/ " + TOKEN, "InvalidURL"),
        ("bad port in address", "https://example.invalid:x/" + TOKEN, "InvalidURL"),
        # The parser quotes these two in its error.
        ("brackets in address", "https://[%s]/x" % TOKEN, "ValueError"),
        ("full-width slash in address", "https://example.invalid\uff0f" + TOKEN, "ValueError"),
        ("secret that is not UTF-8", b"https://\xff/" + TOKEN.encode(), "UnicodeDecodeError"),
        ("plain http off this host", "http://example.invalid/" + TOKEN, NOT_HTTPS),
        ("empty secret", "\n", NOT_HTTPS)):
    address(value)
    beat = new()
    case(name, run(beat, 0), 0)
    assert '"ping_failed","detail":"%s"' % reason in logged[-1] and beat.pinged_at is None, (name, logged[-1])

# A service that accepts and never answers must not hold the loop.
heartbeat.HTTP_TIMEOUT_SECONDS, usual = 0.5, heartbeat.HTTP_TIMEOUT_SECONDS
address(base + "/hang")
started = time.monotonic()
run(new(), 0)
assert time.monotonic() - started < 3 and '"ping_failed"' in logged[-1], logged[-1]
heartbeat.HTTP_TIMEOUT_SECONDS = usual
assert 0 < usual <= 30, usual
print("ok: a silent ping service times out")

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
# The stuck-process alarm: set around each check, cleared before the sleep.
class Done(Exception):
    pass

steps = []
def stop_after_two(_):
    steps.append("sleep")
    if steps.count("sleep") == 2:
        raise Done

real = (heartbeat.signal.alarm, heartbeat.signal.signal, heartbeat.time.sleep, heartbeat.Heartbeat.tick)
heartbeat.signal.alarm = steps.append
heartbeat.signal.signal = lambda *_: None
heartbeat.time.sleep = stop_after_two
heartbeat.Heartbeat.tick = lambda *_: steps.append("tick")
os.environ.update(METRICS_URL=base, PING_URL_FILE=url_file, MAX_AGE_SECONDS="180",
                  PING_SECONDS="240", CHECK_SECONDS="60")
with contextlib.suppress(Done):
    heartbeat.main()
heartbeat.signal.alarm, heartbeat.signal.signal, heartbeat.time.sleep, heartbeat.Heartbeat.tick = real
limit = heartbeat.STUCK_AFTER_SECONDS
assert 60 <= limit <= 300 and steps == [limit, "tick", 0, "sleep"] * 2, steps

stuck = ("import sys, time; sys.path.insert(0, sys.argv[1]); import heartbeat\n"
         "heartbeat.STUCK_AFTER_SECONDS = 1\n"
         "heartbeat.Heartbeat.tick = lambda *_: time.sleep(30)\n"
         "heartbeat.main()\n")
result = subprocess.run([sys.executable, "-c", stuck, work], timeout=10)
assert result.returncode == 1, result.returncode
print("ok: a stuck check ends the process")
server.shutdown()
PY

echo "PASS: fwb heartbeat"
