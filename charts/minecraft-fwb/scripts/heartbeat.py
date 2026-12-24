"""Pings a dead man's switch while the join probe says the server can be joined.

Only success is ever sent. Silence is the alarm, so that a dead cluster, a power
cut and a lost uplink raise it the same way an unjoinable server does, and every
doubt here (no reading, an old one, no address) resolves to not pinging.
"""
import os
import signal
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HTTP_TIMEOUT_SECONDS = 10
# A probe on another node may be slightly ahead of this clock.
MAX_CLOCK_SKEW_SECONDS = 60
# A name lookup can hang past the socket timeout.
STUCK_AFTER_SECONDS = 120


def emit(event, detail=""):
    print('{"event":"%s","detail":"%s"}' % (event, detail), flush=True)


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "heartbeat"})
    with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT_SECONDS) as response:
        return response.status, response.read(1 << 20).decode("utf-8", "replace")


def reading(text, name):
    for line in text.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[0] == name:
            return float(fields[1])
    return None


def joinable(metrics_url, max_age, now):
    """Return None when the probe saw a join recently, else why not."""
    try:
        _, text = fetch(metrics_url)
        current = reading(text, "mc_joinprobe_joinable")
        last = reading(text, "mc_joinprobe_last_joinable_timestamp_seconds")
    except Exception as error:
        return "cannot read the join probe: " + type(error).__name__
    if current is None or last is None:
        return "the join probe publishes no reading"
    if current != 1:
        return "the server is not joinable"
    # The gauge keeps its last value if the probe loop stops, so the time of
    # that value is what says it still means something.
    age = now - last
    if not -MAX_CLOCK_SKEW_SECONDS <= age <= max_age:
        return "the last joinable reading is stale: %.0fs old" % age
    return None


def ping_url(path):
    try:
        with open(path, encoding="utf-8") as handle:
            url = handle.read().strip()
    except OSError:
        return None, "no ping address is mounted"
    parts = urllib.parse.urlsplit(url)
    loopback = parts.scheme == "http" and parts.hostname == "127.0.0.1"
    if not (parts.scheme == "https" and parts.hostname) and not loopback:
        return None, "the ping address is empty or not an https URL"
    return url, None


def ping(path):
    """Send one ping. Return None on success, else why not.

    The address is a credential and several library errors quote it, so only an
    error's type and status code are ever reported.
    """
    try:
        # Parsing is in here too: the parser quotes what it cannot read.
        url, problem = ping_url(path)
        if problem:
            return problem
        status, body = fetch(url)
    except urllib.error.HTTPError as error:
        return "HTTP %d" % error.code
    except Exception as error:
        return type(error).__name__
    # An unknown check and a rate limit both answer 200, told apart by the body.
    if status != 200 or body.strip() != "OK":
        return "HTTP %d, not accepted: check the address is current" % status
    return None


class Heartbeat:
    def __init__(self, metrics_url, url_file, max_age, ping_seconds):
        self.metrics_url = metrics_url
        self.url_file = url_file
        self.max_age = max_age
        self.ping_seconds = ping_seconds
        self.pinged_at = None

    def tick(self, now, monotonic):
        problem = joinable(self.metrics_url, self.max_age, now)
        if problem:
            # So the first good reading afterwards is reported at once.
            self.pinged_at = None
            emit("withheld", problem)
            return
        if self.pinged_at is not None and monotonic - self.pinged_at < self.ping_seconds:
            return
        problem = ping(self.url_file)
        if problem:
            emit("ping_failed", problem)
            return
        self.pinged_at = monotonic
        emit("pinged")


def main():
    # As PID 1 a signal with no handler is ignored.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGALRM, lambda *_: os._exit(1))
    check_seconds = int(os.environ["CHECK_SECONDS"])
    heartbeat = Heartbeat(
        os.environ["METRICS_URL"],
        os.environ["PING_URL_FILE"],
        int(os.environ["MAX_AGE_SECONDS"]),
        int(os.environ["PING_SECONDS"]),
    )
    while True:
        signal.alarm(STUCK_AFTER_SECONDS)
        heartbeat.tick(time.time(), time.monotonic())
        signal.alarm(0)
        time.sleep(check_seconds)


if __name__ == "__main__":
    main()
