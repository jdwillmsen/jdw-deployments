#!/usr/bin/env bash
# Argo CD marks a whole app Degraded when one CronJob's last run failed, which
# pages as critical on top of the job's own warning. A few jobs opt out. This
# renders every production app and fails when one of them loses the opt-out,
# when it sits anywhere but the CronJob's own metadata (Argo reads no other
# level), or when anything else carries it: a failed backup or restore must
# keep turning its app Degraded.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

python3 - "$here" <<'PY' || fail "the CronJob health opt-out is not where it belongs"
import pathlib, re, subprocess, sys, yaml

here = pathlib.Path(sys.argv[1])
KEY = "argocd.argoproj.io/ignore-healthcheck"
OPTED_OUT = {
    "crew-lab/templates/lab-rebuild-cronjob.yaml",
    "minecraft-fwb/templates/version-check-cronjob.yaml",
    "minecraft-fwb/templates/recovery-cronjob.yaml",
    "minecraft-fwb/templates/census-cronjob.yaml",
}
# A job production has switched off is judged too, or it could pick the
# annotation up unseen and ship it the day it is switched on. Helm ignores a
# switch that a chart does not have.
ALL_ON = [
    "backup.enabled", "backup.offsite.enabled", "restore.enabled",
    "census.enabled", "volumeRecovery.enabled", "versionCheck.enabled",
    "scheduledRestart.enabled", "dailyRestart.enabled", "labRebuild.enabled",
    "unitKitGate.enabled", "deployAnnounce.enabled", "netherNet.enabled",
    "listenerWatchdog.enabled", "holdWedgeWatchdog.enabled", "map.enabled",
    "map.history.enabled", "map.history.backfill.enabled",
    "map.rendererCopy.enabled", "map.checks.enabled",
    "map.checks.secret.create", "map.checks.networkPolicyEnforced",
]
# The browser checks refuse to render without an image; this one is made up.
EXTRA = ["map.checks.image.tag=1.0.0", "map.checks.image.digest=sha256:" + "a" * 64]

def occurrences(node, path=()):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == KEY:
                yield path, value
            yield from occurrences(value, path + (key,))
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from occurrences(value, path + (i,))

problems = []
judged = set()
charts = set()
for app in yaml.safe_load((here / "argocd/prd/config.yaml").read_text())["apps"]:
    chart = here / app["chartPath"]
    charts.add(chart.name)
    command = ["helm", "template", "jdwillmsen-" + app["name"], str(chart),
               "--namespace", app["namespace"]]
    for values in app["valueFiles"]:
        command += ["-f", str(chart / values)]
    switches = [f"--set={name}=true" for name in ALL_ON] + [f"--set={pair}" for pair in EXTRA]
    for label, extra in (("production", []), ("every job on", switches)):
        text = subprocess.run(command + extra, check=True, capture_output=True, text=True).stdout
        for chunk in re.split(r"^---$", text, flags=re.M):
            doc = yaml.safe_load(chunk)
            if not doc:
                continue
            source = re.search(r"^# Source: (\S+)", chunk, re.M).group(1)
            kind, name = doc["kind"], doc["metadata"]["name"]
            where = f"{kind}/{name} ({source}, {label})"
            found = list(occurrences(doc))
            wanted = kind == "CronJob" and source in OPTED_OUT
            if kind in ("Job", "CronJob") and extra:
                judged.add(source)
            if wanted and (("metadata", "annotations"), "true") not in found:
                problems.append(f'{where}: metadata.annotations lacks {KEY}: "true"')
            for path, value in found:
                if not (wanted and path == ("metadata", "annotations")):
                    at = ".".join(map(str, path))
                    problems.append(f"{where}: must not carry {KEY} at {at}")

# A template left out of the renders above would pass by not being read.
written = {f"{chart}/templates/{f.name}"
           for chart in charts
           for f in (here / "charts" / chart / "templates").iterdir()
           if re.search(r"^kind:\s*(Job|CronJob)\s*$", f.read_text(), re.M)}
problems += [f"{t}: holds a Job or CronJob that no render produced" for t in sorted(written - judged)]
problems += [f"{t}: expected to opt out, but renders no CronJob" for t in sorted(OPTED_OUT - judged)]

if problems:
    print("\n".join(sorted(set(problems))))
    sys.exit(1)
print(f"OK: {len(judged)} Job templates judged, the opt-out is on exactly {len(OPTED_OUT)} CronJobs")
PY
