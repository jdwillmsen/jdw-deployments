#!/usr/bin/env bash
# A night with no successful backup: a failed run, a hung one and one never
# started must each page once; a normal or slow night, a failed run that is made
# again by hand in time, a suspended CronJob, a kube-state-metrics restart and a
# missing metric must stay quiet. Every case asserts a page somewhere, so that
# none of them passes with the rule gone.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

if ! command -v promtool >/dev/null 2>&1; then
  # CI installs promtool; this only lets the suite run on a box without it.
  echo "SKIP: promtool not on PATH; backup schedule rule not verified"
  exit 0
fi

helm template minecraft-fwb "$root/charts/minecraft-fwb" -n jdwillmsen-prd \
  -f "$root/charts/minecraft-fwb/values.yaml" \
  --show-only templates/backup-schedule-rule.yaml > "$work/render.yaml" \
  || fail "the chart renders no missed-backup rule"
python3 -c 'import sys, yaml
yaml.safe_dump({"groups": yaml.safe_load(open(sys.argv[1]))["spec"]["groups"]}, open(sys.argv[2], "w"), width=10**6)' \
  "$work/render.yaml" "$work/rules.yaml"

# Time 0 is midnight, so 04:00 is 14400 and the next night's is 100800. One
# sample a minute. YESTERDAY is the run before time 0, which succeeded.
python3 - "$work/tests.yaml" <<'PY'
import sys, yaml

FOUR, NEXT = 14400, 100800
YESTERDAY = FOUR - 86400
L = '{namespace="%s",cronjob="%s",pod="%s"}'
METRIC = {"last": "kube_cronjob_status_last_schedule_time", "next": "kube_cronjob_next_schedule_time",
          "ok": "kube_cronjob_status_last_successful_time", "suspend": "kube_cronjob_spec_suspend"}
END = 2400

def values(steps, start=0):
    """steps: (from minute, value) pairs, each held until the next or END"""
    out = ["_x%d" % start] if start else []
    for i, (at, v) in enumerate(steps):
        until = steps[i + 1][0] if i + 1 < len(steps) else END
        out.append("_x%d" % (until - at) if v is None else "%d+0x%d" % (v, until - at - 1))
    return " ".join(out)

def series(pod="ksm-a", ns="jdwillmsen-prd", job="minecraft-fwb-backup", **kinds):
    return [{"series": METRIC[k] + L % (ns, job, pod), "values": v if isinstance(v, str) else values(v)}
            for k, v in kinds.items()]

# What a second kube-state-metrics pod would report from two nights back.
def lagging(**over):
    then = YESTERDAY - 86400
    kinds = dict(last=[(0, then)], next=[(0, YESTERDAY)], ok=[(0, then + 180)], suspend=RUNNING)
    kinds.update(over)
    return series("ksm-old", **kinds)

def at(time, firing):
    return {"expr": 'count(ALERTS{alertname="JdwillmsenMinecraftBackupMissed",alertstate="firing"}) or vector(0)',
            "eval_time": time, "exp_samples": [{"value": firing}]}

RUNNING = [(0, 0)]
# A night whose 04:00 run is started and never succeeds.
started = dict(last=[(0, YESTERDAY), (240, FOUR)], next=[(0, FOUR), (240, NEXT)])
never = dict(last=[(0, YESTERDAY)], next=[(0, FOUR)])
unchanged = [(0, YESTERDAY + 180)]

cases = [
    ("a run that was never started pages a little over two hours on",
     series(**never, ok=unchanged, suspend=RUNNING),
     [at("6h14m", 0), at("6h16m", 1), at("20h", 1)]),
    ("a run that failed pages at the same time",
     series(**started, ok=unchanged, suspend=RUNNING),
     [at("5h", 0), at("6h14m", 0), at("6h16m", 1), at("20h", 1)]),
    ("a hung run is one page, still one when the next night is held back behind it",
     series(last=[(0, YESTERDAY), (240, FOUR)], next=[(0, FOUR), (240, NEXT)], ok=unchanged, suspend=RUNNING),
     [at("6h16m", 1), at("28h1m", 1), at("30h16m", 1), at("39h", 1)]),
    ("a normal night and a slow successful one are quiet, and a failed one after them is not",
     series(last=[(0, YESTERDAY), (240, FOUR), (1680, NEXT)], next=[(0, FOUR), (240, NEXT), (1680, NEXT + 86400)],
            ok=[(0, YESTERDAY + 180), (299, FOUR + 3540)], suspend=RUNNING),
     [at("4h30m", 0), at("6h16m", 0), at("20h", 0), at("30h14m", 0), at("30h16m", 1)]),
    ("a failed run made again in time stays quiet, and the next failed night pages",
     series(last=[(0, YESTERDAY), (240, FOUR), (1680, NEXT)], next=[(0, FOUR), (240, NEXT), (1680, NEXT + 86400)],
            ok=[(0, YESTERDAY + 180), (330, FOUR + 5400)], suspend=RUNNING),
     [at("6h16m", 0), at("20h", 0), at("30h16m", 1)]),
    ("a failed run made again after the page clears it",
     series(**started, ok=[(0, YESTERDAY + 180), (600, FOUR + 21600)], suspend=RUNNING),
     [at("6h16m", 1), at("9h59m", 1), at("10h1m", 0), at("20h", 0)]),
    ("a suspended CronJob is quiet, whichever way the night went, until it is resumed",
     series(**started, ok=unchanged, suspend=[(0, 1), (600, 0)]),
     [at("6h16m", 0), at("9h59m", 0), at("10h16m", 1)]),
    ("a suspended CronJob with the run never started is quiet until it is resumed",
     series(**never, ok=unchanged, suspend=[(0, 1), (600, 0)]),
     [at("6h16m", 0), at("9h59m", 0), at("10h16m", 1)]),
    ("a kube-state-metrics restart is quiet, and does not lose a later page",
     series(last="%d+0x239 %d+0x119 stale" % (YESTERDAY, FOUR),
            next="%d+0x239 %d+0x119 stale" % (FOUR, NEXT), ok="%d+0x243 %d+0x115 stale" % (YESTERDAY + 180, FOUR + 180),
            suspend="0+0x359 stale")
     + series("ksm-b", last=values([(375, FOUR), (1680, NEXT)], 375), next=values([(375, NEXT), (1680, NEXT + 86400)], 375),
              ok=values([(375, FOUR + 180)], 375), suspend=values([(375, 0)], 375)),
     [at("6h5m", 0), at("6h30m", 0), at("10h", 0), at("30h16m", 1)]),
    ("missing schedule metrics after a good night are quiet, and a failed night after them is not",
     series(last=[(0, None), (600, FOUR), (1680, NEXT)], next=[(0, None), (600, NEXT), (1680, NEXT + 86400)],
            ok=[(0, YESTERDAY + 180), (244, FOUR + 180)], suspend=RUNNING),
     [at("6h16m", 0), at("20h", 0), at("30h16m", 1)]),
    ("every metric missing is quiet, and the page follows once they are back",
     series(last=[(0, None), (600, FOUR)], next=[(0, None), (600, NEXT)], ok=[(0, None), (600, YESTERDAY + 180)],
            suspend=[(0, None), (600, 0)]),
     [at("6h16m", 0), at("9h59m", 0), at("10h16m", 1)]),
    ("a missing suspend metric is quiet, and the page follows once it is back",
     series(**started, ok=unchanged, suspend=[(0, None), (600, 0)]),
     [at("6h16m", 0), at("9h59m", 0), at("10h16m", 1)]),
    ("a CronJob that has never succeeded pages for the run it started",
     series(**started, suspend=RUNNING),
     [at("5h59m", 0), at("6h16m", 1)]),
    ("a failed night stays paged past the next start, until a run succeeds",
     series(last=[(0, YESTERDAY), (240, FOUR), (1680, NEXT)], next=[(0, FOUR), (240, NEXT), (1680, NEXT + 86400)],
            ok=[(0, YESTERDAY + 180), (1900, NEXT + 13200)], suspend=RUNNING),
     [at("6h16m", 1), at("28h30m", 1), at("31h30m", 1), at("31h41m", 0), at("39h", 0)]),
    ("a failed night after a run by hand the afternoon before still pages",
     series(**started, ok=[(0, FOUR - 36000)], suspend=RUNNING),
     [at("6h14m", 0), at("6h16m", 1)]),
    ("a run never started after a run by hand the afternoon before still pages",
     series(**never, ok=[(0, FOUR - 36000)], suspend=RUNNING),
     [at("6h14m", 0), at("6h16m", 1)]),
    ("a fresh install with no run yet is quiet until the first one is due",
     series(next=[(0, FOUR)], suspend=RUNNING),
     [at("3h", 0), at("6h14m", 0), at("6h16m", 1)]),
    ("another CronJob and another namespace failing do not page this one",
     series(last=[(0, YESTERDAY), (240, FOUR)], next=[(0, FOUR), (240, NEXT)], ok=[(0, YESTERDAY + 180), (244, FOUR + 180)], suspend=RUNNING)
     + series(job="other-backup", **started, ok=unchanged, suspend=RUNNING)
     + series(ns="other-prd", **started, ok=unchanged, suspend=RUNNING),
     [at("6h16m", 0), at("20h", 0)]),
    ("a lagging second report does not page a good night",
     series(last=[(0, YESTERDAY), (240, FOUR)], next=[(0, FOUR), (240, NEXT)], ok=[(0, YESTERDAY + 180), (244, FOUR + 180)], suspend=RUNNING)
     + lagging(),
     [at("4h30m", 0), at("6h16m", 0), at("20h", 0)]),
    ("a lagging second report neither hastens nor hides a failed night",
     series(**started, ok=[(0, FOUR - 36000)], suspend=RUNNING) + lagging(),
     [at("5h", 0), at("6h14m", 0), at("6h16m", 1), at("20h", 1)]),
    ("a suspension one report has not caught up with is still a suspension",
     series(**started, ok=unchanged, suspend=[(0, 1)]) + lagging(),
     [at("6h16m", 0), at("20h", 0)]),
    ("two reports of the same failed night page once",
     series(**started, ok=[(0, FOUR - 36000)], suspend=RUNNING)
     + series("ksm-b", **started, ok=[(0, FOUR - 36000)], suspend=RUNNING),
     [at("6h14m", 0), at("6h16m", 1), at("20h", 1)]),
    ("two reports of a CronJob that has never succeeded page once",
     series(**started, suspend=RUNNING) + series("ksm-b", **started, suspend=RUNNING),
     [at("5h59m", 0), at("6h16m", 1)]),
    ("a success a little over a day old holds the page through the next start",
     series(last=[(0, YESTERDAY), (240, FOUR), (1680, NEXT)], next=[(0, FOUR), (240, NEXT), (1680, NEXT + 86400)],
            ok=[(0, FOUR - 10800)], suspend=RUNNING),
     [at("6h16m", 1), at("28h30m", 1)]),
    ("a success under 26h old at the next start lets the page go only until it passes 26h",
     series(last=[(0, YESTERDAY), (240, FOUR), (1680, NEXT)], next=[(0, FOUR), (240, NEXT), (1680, NEXT + 86400)],
            ok=[(0, FOUR - 5400)], suspend=RUNNING),
     [at("6h16m", 1), at("28h20m", 0), at("28h50m", 1)]),
]

yaml.safe_dump({"rule_files": ["rules.yaml"], "evaluation_interval": "1m",
                "tests": [{"interval": "1m", "name": n, "input_series": s, "promql_expr_test": c}
                          for n, s, c in cases]},
               open(sys.argv[1], "w"), sort_keys=False, width=10**6)
PY

( cd "$work" && promtool test rules tests.yaml ) || fail "missed-backup alert tests did not pass"

# A warning without the tenant label is not sent to the channel the owner reads.
python3 -c 'import sys, yaml
r = yaml.safe_load(open(sys.argv[1]))["groups"][0]["rules"][0]
assert r["labels"] == {"severity": "warning", "namespace": "jdwillmsen-prd", "tenant": "jdwillmsen"}, r["labels"]' \
  "$work/rules.yaml" || fail "the alert does not carry the labels it is routed by"

echo "PASS: a failed, hung or never-started backup pages once the same morning, and good nights, reruns, suspension, restarts and missing metrics stay quiet"
