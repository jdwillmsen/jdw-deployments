#!/usr/bin/env bash
# Monthly FWB copies: the first good night of each month is kept for 12 months,
# a bad archive is skipped, expiry waits 12 months, and nightly retention is
# unchanged. The script and the missing-copy rule come from the rendered chart.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"

fail() { echo "FAIL: $1"; exit 1; }

helm template minecraft-fwb "$here/charts/minecraft-fwb" --namespace jdwillmsen-prd \
  -f "$here/charts/minecraft-fwb/values.yaml" > "$work/rendered.yaml"

python3 - "$work" <<'PY'
import sys, yaml
work = sys.argv[1]
for d in yaml.safe_load_all(open(work + "/rendered.yaml")):
    if not d:
        continue
    if d["kind"] == "ConfigMap" and d["metadata"]["name"].endswith("-backup-retention"):
        open(work + "/retention.py", "w").write(d["data"]["backup-retention.py"])
    if d["kind"] == "PrometheusRule" and d["metadata"]["name"].endswith("-world-integrity"):
        open(work + "/rules.yaml", "w").write(yaml.safe_dump({"groups": d["spec"]["groups"]}, sort_keys=False))
    if d["kind"] == "CronJob" and d["metadata"]["name"].endswith("-backup"):
        open(work + "/job.sh", "w").write(d["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["args"][0])
PY
[ -s "$work/retention.py" ] || fail "the chart does not ship the retention script"
cmp -s "$work/retention.py" "$here/charts/minecraft-fwb/scripts/backup-retention.py" || fail "the shipped ConfigMap differs from scripts/backup-retention.py"
grep -q -- '--monthly-months' "$work/job.sh" || fail "the backup job does not keep monthly copies"
months_env() {
  python3 -c 'import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d["kind"] == "CronJob" and d["metadata"]["name"].endswith("-backup"):
        env = d["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]
        print(next(e["value"] for e in env if e["name"] == "RETENTION_MONTHLY_MONTHS"))' "$1"
}
got="$(months_env "$work/rendered.yaml")"
[ "$got" = 12 ] || fail "chart default renders RETENTION_MONTHLY_MONTHS '$got', not 12"
helm template minecraft-fwb "$here/charts/minecraft-fwb" --namespace jdwillmsen-prd \
  --set backup.retention.monthlyKeepMonths=0 > "$work/disabled.yaml"
got="$(months_env "$work/disabled.yaml")"
[ "$got" = 0 ] || fail "monthlyKeepMonths=0 renders RETENTION_MONTHLY_MONTHS '$got', so it cannot disable monthly copies"
! grep -q JdwillmsenMinecraftWorldMonthlyBackupMissing "$work/disabled.yaml" || fail "monthlyKeepMonths=0 still renders the monthly-copy alert"

python3 -I - "$work/retention.py" <<'PY' || fail "monthly retention decided wrongly"
import os, random, subprocess, sys, tempfile

SCRIPT = sys.argv[1]
MIN = 1000

def make(specs):
    """specs: {stamp or date: dict(chunks=, size=, quiesced=, monthly=)}"""
    d = tempfile.mkdtemp()
    for key, spec in specs.items():
        stamp = key if "T" in key else key + "T040059Z"
        name = "fwb-%s.tar.gz" % stamp
        open(os.path.join(d, name), "wb").write(b"x" * spec.get("size", 2000))
        meta = ["quiesced=%d" % spec.get("quiesced", 1)]
        if spec.get("chunks") is not None:
            meta.append("chunks=%d" % spec["chunks"])
        if spec.get("monthly"):
            meta.append("monthly=%s" % spec["monthly"])
        open(os.path.join(d, name + ".meta"), "w").write("\n".join(meta) + "\n")
    return d

def run(d, now, *extra, keep=14, hard_max=20, months=12):
    p = subprocess.run([sys.executable, "-I", SCRIPT, "trim", "--dir", d, "--keep", str(keep),
                        "--hard-max", str(hard_max), "--min-bytes", str(MIN),
                        "--monthly-months", str(months), "--now", now,
                        "--metrics-out", d + "/m.txt", *extra], capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    left = sorted(f[4:-7] for f in os.listdir(d) if f.endswith(".tar.gz"))
    marks = {}
    for f in os.listdir(d):
        if f.endswith(".meta") and os.path.isfile(os.path.join(d, f)):
            for line in open(os.path.join(d, f)):
                if line.startswith("monthly="):
                    marks[f[4:-12]] = line.strip().split("=", 1)[1]
    return left, marks, p.stdout + p.stderr, open(d + "/m.txt").read()

def stamps(days, month="202611"):
    return ["%s%02dT040059Z" % (month, d) for d in days]

# Choosing: the first good night of November is marked, later nights are not.
nov = {s: {"chunks": 150000 + i} for i, s in enumerate(stamps(range(1, 21)))}
left, marks, out, m = run(make(nov), "20261120")
assert marks.get("20261101T040059Z") == "202611", marks
assert "20261102T040059Z" not in marks, marks
assert "20261101T040059Z" in left, left
assert 'backup_archive_monthly{backup_job="backup",artifact="world",archive="20261101T040059Z",month="202611"} 1' in m
assert 'backup_monthly_newest_month{backup_job="backup",artifact="world"} 24323' in m
assert 'backup_monthly_copies{backup_job="backup",artifact="world"} 1' in m

# A mark that is already right is not rewritten. The replacement is a new file,
# so an unchanged inode means nothing was written.
d = make(nov)
meta = d + "/fwb-20261101T040059Z.tar.gz.meta"
run(d, "20261120")
first = os.stat(meta).st_ino
left, marks, out, m = run(d, "20261121")
assert marks.get("20261101T040059Z") == "202611", marks
assert os.stat(meta).st_ino == first, "an already marked .meta was rewritten"

# Skipping a bad archive: day 1 is under the size floor, day 2 has no chunk
# count, so day 3 is the November copy.
bad = {s: {"chunks": 150000} for s in stamps(range(1, 21))}
bad["20261101T040059Z"] = {"chunks": 150000, "size": 10}
bad["20261102T040059Z"] = {"chunks": None, "quiesced": 0}
left, marks, out, m = run(make(bad), "20261120")
assert "20261101T040059Z" not in marks and "20261102T040059Z" not in marks, marks
assert marks.get("20261103T040059Z") == "202611", marks
assert 'backup_monthly_newest_month{backup_job="backup",artifact="world"} 24323' in m

# A month whose every night is bad has no copy, and the metric says so.
none = {s: {"chunks": None, "size": 10} for s in stamps(range(1, 16))}
left, marks, out, m = run(make(none), "20261120")
assert marks == {}, marks
assert 'backup_monthly_newest_month{backup_job="backup",artifact="world"} 0' in m

# Nightly retention stays 14: 20 November nights keep the newest 14 nightlies
# plus the monthly copy, which does not occupy a nightly slot.
left, marks, out, m = run(make(nov), "20261120")
nightly = [s for s in left if s != "20261101T040059Z"]
assert nightly == stamps(range(7, 21)), (nightly, left)
assert len(left) == 15, left

# The same 20 nights with monthly copies disabled trim to the newest 14, as
# the existing retention tests require.
left, marks, out, m = run(make(nov), "20261120", months=0)
assert left == stamps(range(7, 21)), left
assert marks == {}, marks
assert "backup_monthly_newest_month" not in m, "switched off, but still published for the alert"

# Expiry only after 12 months: a January 2026 copy is still kept on
# 2026-12-31, and goes on 2027-01-01. Nightly files of those later months
# follow the 14-day rule.
old = {
    "20260101T040059Z": {"chunks": 140000, "monthly": "202601"},
    "20261220T040059Z": {"chunks": 150000},
}
for d in range(21, 32):
    old["202612%02dT040059Z" % d] = {"chunks": 150000 + d}
left, marks, out, m = run(make(old), "20261231")
assert "20260101T040059Z" in left, left
assert marks.get("20260101T040059Z") == "202601", marks
left, marks, out, m = run(make(old), "20270101")
assert "20260101T040059Z" not in left, left
assert "20260101T040059Z" not in marks, marks

# Expiry never overrides a hold or protection, and the pre-build pass never
# expires anything. Same day as above, with one reason to keep at a time.
JAN = "20260101T040059Z"

def expired_case(jan_chunks, night_chunks, nights):
    specs = {JAN: {"chunks": jan_chunks, "monthly": "202601"}}
    for s in nights:
        specs[s] = {"chunks": night_chunks}
    return make(specs)

december = stamps(range(12, 32), "202612")

# Held: all 20 nights stay too, so the expired copy takes no hardMax place.
d = expired_case(140000, 150000, december)
left, marks, out, m = run(d, "20270101", "--lost", "3")
assert left == [JAN] + december, (left, out)
assert marks.get(JAN) == "202601", marks
assert "keep fwb-%s.tar.gz" % JAN in out, out
# It goes on the first pass with nothing held.
left, marks, out, m = run(d, "20270102")
assert JAN not in left and JAN not in marks, (left, marks)

# Protected: the highest chunk count, with nothing held.
left, marks, out, m = run(expired_case(163000, 162000, december), "20270101", "--lost", "0")
assert JAN in left, (left, out)
assert "keep fwb-%s.tar.gz chunks=163000 quiesced=1 (highest-chunk-count)" % JAN in out, out

# Pre-build pass: not held and not protected, and still not deleted.
left, marks, out, m = run(expired_case(140000, 150000, december), "20270101", "--budget-only")
assert JAN in left, (left, out)

# A monthly copy older than the nightly window is still kept at 11 months.
keep_old = {"20260201T040059Z": {"chunks": 141000, "monthly": "202602"}}
for d in range(18, 32):
    keep_old["202612%02dT040059Z" % d] = {"chunks": 150000}
left, marks, out, m = run(make(keep_old), "20261231")
assert "20260201T040059Z" in left, left

# Keeping monthly copies may only ever keep more: whatever a run without them
# leaves of a directory, a run with them leaves too, archive by archive.
BUDGET = 17179869184
NIGHTLY_BYTES = 900000000

def make_sparse(nightly_stamps, monthly_stamps):
    d = tempfile.mkdtemp()
    for stamp in list(nightly_stamps) + list(monthly_stamps):
        name = "fwb-%s.tar.gz" % stamp
        with open(os.path.join(d, name), "wb") as f:
            f.truncate(NIGHTLY_BYTES)
        meta = ["quiesced=1", "chunks=150000"]
        if stamp in monthly_stamps:
            meta.append("monthly=%s" % stamp[:6])
        open(os.path.join(d, name + ".meta"), "w").write("\n".join(meta) + "\n")
    return d

hold = ("--lost", "3", "--budget-bytes", str(BUDGET))
prebuild = hold + ("--reserve-bytes", str(2 * NIGHTLY_BYTES), "--budget-only")
copies = ["2026%02d01T040059Z" % m for m in range(1, 12)]
expired = "20251201T040059Z"

def on_and_off(nights, copies, extra, now="20261231"):
    off = run(make_sparse(nights, copies), now, *extra, months=0)[0]
    on = run(make_sparse(nights, copies), now, *extra)[0]
    return on, off

# Over the budget the oldest unprotected night goes, not the one after the
# month's copy: 1 December is the copy and stays, 2 December stays as well.
nights = stamps(range(1, 19), "202612")
on, off = on_and_off(nights, [], prebuild, "20261218")
assert off == nights[1:], off
assert on == nights, on

rng = random.Random(585)
for case in range(40):
    first = rng.randint(1, 16)
    nights = [s for s in stamps(range(first, 32), "202612") if rng.random() > 0.12]
    old = [s for s in [expired] + copies if rng.random() > 0.2]
    for extra in (hold, prebuild, ("--budget-bytes", str(BUDGET))):
        on, off = on_and_off(nights, old, extra)
        assert set(off) <= set(on), (case, extra, sorted(set(off) - set(on)))
        assert set(on) - set(off) <= set(old) | {nights[0]}, (case, extra, on, off)
        assert [s for s in on if s in copies] == [s for s in old if s != expired], (case, extra, on)

# An accepted shrink, and one night on which the acknowledgement cannot be read:
# May's copy from before the shrink is then the "best" archive. It must not take
# the protection and the place of 5 December, the best one since.
nights = stamps([1, 5] + list(range(18, 32)), "202612")  # 1 December is the copy for December
def shrunk(with_copy):
    d = make_sparse(nights, ["20260501T040059Z"] if with_copy else [])
    for f in os.listdir(d):
        if f.endswith(".tar.gz"):
            os.truncate(os.path.join(d, f), 1110000000)
    for s, n in (("20260501T040059Z", 160000), ("20261205T040059Z", 150500)):
        if os.path.exists(d + "/fwb-%s.tar.gz.meta" % s):
            open(d + "/fwb-%s.tar.gz.meta" % s, "w").write("quiesced=1\nchunks=%d\nmonthly=%s\n" % (n, s[:6] if n == 160000 else ""))
    return d
tight = ("--budget-bytes", str(BUDGET), "--reserve-bytes", "2220000000", "--budget-only")
assert run(shrunk(False), "20261231", *tight)[0] == nights
assert run(shrunk(True), "20261231", *tight)[0] == ["20260501T040059Z"] + nights

# A sidecar that is there but cannot be read: its archive is kept, whatever it
# is. A directory in its place fails to open for any user, root included.
d = expired_case(150000, 150000, december)
os.remove(d + "/fwb-%s.tar.gz.meta" % JAN)
os.mkdir(d + "/fwb-%s.tar.gz.meta" % JAN)
left, marks, out, m = run(d, "20261231")
assert JAN in left and "cannot read" in out, (left, out)

# Nor is such a sidecar replaced by one that holds only the mark, when the count
# comes from the acknowledgement. The missing mark does not cost the metrics.
d = make(nov)
broken = "20261101T040059Z"
os.remove(d + "/fwb-%s.tar.gz.meta" % broken)
os.mkdir(d + "/fwb-%s.tar.gz.meta" % broken)
open(d + "/backfill.txt", "w").write(broken + "=150000\n")
left, marks, out, m = run(d, "20261120", "--backfill", d + "/backfill.txt")
assert os.path.isdir(d + "/fwb-%s.tar.gz.meta" % broken), "an unreadable sidecar was replaced"
assert "cannot mark fwb-%s" % broken in out, out
assert 'backup_retention_archives{backup_job="backup",artifact="world"} 15' in m, m

# The same when only the read fails and the file could be replaced: invalid text,
# and a refused read, which root does not get.
def only_read_fails(raw, mode):
    d = make(nov)
    meta = d + "/fwb-%s.tar.gz.meta" % broken
    open(meta, "wb").write(raw)
    os.chmod(meta, mode)
    open(d + "/backfill.txt", "w").write(broken + "=150000\n")
    p = subprocess.run([sys.executable, "-I", SCRIPT, "trim", "--dir", d, "--keep", "14", "--hard-max", "20", "--min-bytes", str(MIN),
                        "--now", "20261120", "--backfill", d + "/backfill.txt"], capture_output=True, text=True)
    assert p.returncode == 0 and "cannot mark fwb-%s" % broken in p.stderr, p.stderr
    os.chmod(meta, 0o600)
    assert open(meta, "rb").read() == raw, "an unreadable sidecar was replaced"

only_read_fails(b"quiesced=1\nsource_replicas=\xff\n", 0o600)
if os.geteuid() != 0:
    only_read_fails(b"quiesced=1\nsource_replicas=1\n", 0)

# A mark for another month, as in a copied sidecar, does not expire an archive.
odd = {s: {"chunks": 150000} for s in stamps(range(1, 6), "202612")}
odd["20261203T040059Z"]["monthly"] = "202501"
left, marks, out, m = run(make(odd), "20261205")
assert left == stamps(range(1, 6), "202612"), left

print("monthly retention cases pass")
PY

if ! command -v promtool >/dev/null 2>&1; then
  echo "SKIP: promtool not on PATH; monthly-copy alert not verified"
  echo "PASS: test-backup-monthly"
  exit 0
fi
promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rules"

python3 -I - "$work" <<'PY'
import sys, yaml
work = sys.argv[1]
ann = {}
for g in yaml.safe_load(open(work + "/rules.yaml"))["groups"]:
    for r in g["rules"]:
        if r.get("alert") == "JdwillmsenMinecraftWorldMonthlyBackupMissing":
            ann = r["annotations"]
assert ann, "the monthly-copy alert is not in the rendered rules"
L = 'namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world"'
firing = [{"exp_labels": {"severity": "warning", "namespace": "jdwillmsen-prd",
                          "backup_job": "minecraft-fwb-backup", "artifact": "world",
                          "tenant": "jdwillmsen"},
           "exp_annotations": ann}]
def series(s, v):
    return {"series": s + "{" + L + "}", "values": v}
# Unix 0 is 1970-01-01, so day 7 starts at 6d and 1 February at 31d. A constant
# series stands for metrics carried over by runs that could not renew them.
JAN = 1970 * 12 + 1
def case(name, newest, checks, reported=1):
    return {"interval": "1h", "name": name,
            "input_series": [series("backup_monthly_newest_month", "%d+0x1000" % newest),
                             series("backup_state_reported", "%d+0x1000" % reported)],
            "alert_rule_test": [{"eval_time": t, "alertname": "JdwillmsenMinecraftWorldMonthlyBackupMissing",
                                 "exp_alerts": firing if fires else []} for t, fires in checks]}
tests = [
    case("this month has no copy: from day 7", JAN - 1, [("5d", False), ("6d2h", True)]),
    case("no copy last month either: in the first week", JAN - 2, [("2d", True)]),
    case("no copy at all", 0, [("2d", True)]),
    case("a kept copy stays quiet, also on the 1st before the job ran", JAN, [("8d", False), ("31d2h", False), ("36d", False)]),
    case("a value from last month does not vouch for this one", JAN, [("37d2h", True), ("40d", True)]),
    case("placeholder state does not page", JAN - 2, [("8d", False)], reported=0),
]
with open(work + "/tests.yaml", "w") as f:
    yaml.safe_dump({"rule_files": ["rules.yaml"], "evaluation_interval": "1h", "tests": tests}, f, sort_keys=False)
PY
(cd "$work" && promtool test rules tests.yaml) > "$work/promtool.log" 2>&1 || { cat "$work/promtool.log"; fail "monthly-copy alert cases failed"; }
echo "PASS: test-backup-monthly"
