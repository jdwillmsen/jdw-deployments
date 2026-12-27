#!/usr/bin/env bash
# The nightly backup not being started: a normal night, a run made by hand, a
# suspended CronJob, a kube-state-metrics restart and a missing metric must all
# stay quiet, and a run that was due and never started must page. Every case
# asserts a page somewhere, so that none of them passes with the rule gone.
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
  || fail "the chart renders no backup schedule rule"
python3 -c 'import sys, yaml
yaml.safe_dump({"groups": yaml.safe_load(open(sys.argv[1]))["spec"]["groups"]}, open(sys.argv[2], "w"), width=10**6)' \
  "$work/render.yaml" "$work/rules.yaml"

# Time 0 is midnight, so 04:00 is 14400 and the next night's is 100800. One
# sample a minute.
python3 - "$work/tests.yaml" <<'PY'
import sys, yaml

FOUR, NEXT = 14400, 100800
L = '{namespace="jdwillmsen-prd",cronjob="minecraft-fwb-backup"%s}'

def series(metric, values, pod="ksm-a"):
    return {"series": metric + L % ',pod="%s"' % pod, "values": values}

def flat(value, minutes):
    return "%d+0x%d" % (value, minutes - 1)

def at(time, firing):
    return {"expr": 'count(ALERTS{alertname="JdwillmsenMinecraftBackupNotStarted",alertstate="firing"}) or vector(0)',
            "eval_time": time, "exp_samples": [{"value": firing}]}

DAY = 1800
nxt, sus = "kube_cronjob_next_schedule_time", "kube_cronjob_spec_suspend"
cases = [
    ("a run that was due and never started pages a little over two hours on",
     [series(nxt, flat(FOUR, DAY)), series(sus, flat(0, DAY))],
     [at("6h14m", 0), at("6h16m", 1), at("20h", 1)]),
    ("a normal night is quiet, and the next one missed is not",
     [series(nxt, flat(FOUR, 241) + " " + flat(NEXT, 1800)), series(sus, flat(0, 2041))],
     [at("6h16m", 0), at("20h", 0), at("30h14m", 0), at("30h16m", 1)]),
    ("a run made by hand in the day neither pages nor hides the missed night",
     [series(nxt, flat(FOUR, 241) + " " + flat(NEXT, 1800)), series(sus, flat(0, 2041)),
      series("kube_cronjob_status_last_successful_time", flat(FOUR, 900) + " " + flat(54000, 1141))],
     [at("15h30m", 0), at("20h", 0), at("30h16m", 1)]),
    ("a suspended CronJob is quiet until it is resumed with the run still owed",
     [series(nxt, flat(FOUR, DAY)), series(sus, flat(1, 600) + " " + flat(0, 1200))],
     [at("6h16m", 0), at("9h59m", 0), at("10h16m", 1)]),
    ("a kube-state-metrics restart is quiet, and does not lose a later page",
     [series(nxt, flat(FOUR, 241) + " " + flat(NEXT, 119) + " stale"),
      series(sus, flat(0, 360) + " stale"),
      series(nxt, "_x375 " + flat(NEXT, 1600), "ksm-b"),
      series(sus, "_x375 " + flat(0, 1600), "ksm-b")],
     [at("6h5m", 0), at("6h30m", 0), at("10h", 0), at("30h16m", 1)]),
    ("a missing metric is quiet, and the page follows once it is back",
     [series(nxt, "_x600 " + flat(FOUR, 1200)), series(sus, flat(0, DAY))],
     [at("6h16m", 0), at("9h59m", 0), at("10h16m", 1)]),
]

yaml.safe_dump({"rule_files": ["rules.yaml"], "evaluation_interval": "1m",
                "tests": [{"interval": "1m", "name": n, "input_series": s, "promql_expr_test": c}
                          for n, s, c in cases]},
               open(sys.argv[1], "w"), sort_keys=False, width=10**6)
PY

( cd "$work" && promtool test rules tests.yaml ) || fail "backup schedule alert tests did not pass"

# A warning without the tenant label is not sent to the channel the owner reads.
python3 -c 'import sys, yaml
r = yaml.safe_load(open(sys.argv[1]))["groups"][0]["rules"][0]
assert r["labels"] == {"severity": "warning", "namespace": "jdwillmsen-prd", "tenant": "jdwillmsen"}, r["labels"]' \
  "$work/rules.yaml" || fail "the alert does not carry the labels it is routed by"

echo "PASS: a backup that never started pages the same morning, and normal nights, manual runs, suspension, restarts and missing metrics stay quiet"
