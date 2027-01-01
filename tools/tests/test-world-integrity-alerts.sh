#!/usr/bin/env bash
# Proves the world-integrity alerts fire on data loss and stay quiet on
# everything a played-in world does by itself.
#
# Two failure modes these cases exist for, both of which this repo has already
# shipped once:
#
#  1. An alert held by `for:` needs the condition true at *every* evaluation in
#     the window. The signals here go absent -- a map pod restart takes the
#     chunk gauges away, and the corruption line is followed by the server
#     shutting down and taking the bridge with it -- so the window has to live
#     inside the expression. The cases below assert the page survives the thing
#     that measured it disappearing.
#  2. A baseline computed per series resets itself when the series' identity
#     changes. JdwillmsenMinecraftWorldArchiveShrank shipped that way and went
#     quiet on 2026-10-03 with the archive still 3.8% short, because the new
#     exporter pod's only history was the value being tested. The
#     baseline-reset case runs the old expression beside the new one on the
#     same fixture and asserts the old one says nothing -- otherwise the fix is
#     untested and the next rule of this shape repeats it.
#
# The rules are extracted from the rendered chart rather than copied here, so
# the cases cannot drift away from what actually ships.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

if ! command -v promtool >/dev/null 2>&1; then
  # Loud rather than silent: a skipped alert test is an untested alert. CI
  # installs promtool so this branch is never taken there; locally it lets the
  # rest of the suite run on a machine without it.
  echo "SKIP: promtool not on PATH; world-integrity rules not verified"
  exit 0
fi

# Rendered into the production namespace because every rule stamps
# `namespace: {{ .Release.Namespace }}` as a label and pins the same value
# inside its expression. Rendering into helm's default would test a namespace
# that never ships.
helm template minecraft-fwb "$here/charts/minecraft-fwb" \
  --namespace jdwillmsen-prd \
  -f "$here/charts/minecraft-fwb/values.yaml" \
  | python3 -c "
import sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'PrometheusRule' and doc['metadata']['name'].endswith('-world-integrity'):
        print(yaml.safe_dump({'groups': doc['spec']['groups']}, sort_keys=False))
" > "$work/rules.yaml"
[ -s "$work/rules.yaml" ] || fail "could not extract the world-integrity rules from the chart"

promtool check rules "$work/rules.yaml" >/dev/null || fail "promtool rejected the rendered rules"

# The alert relay reads `value` as the size of a loss, so only the rules that
# can count one may set it, and only as the bare number.
python3 - "$work/rules.yaml" <<'PY' || fail "the value annotation is not where the relay needs it"
import sys, yaml
rules = [r for g in yaml.safe_load(open(sys.argv[1]))["groups"] for r in g["rules"]]
got = {r["alert"]: r["annotations"]["value"] for r in rules if "value" in r["annotations"]}
want = {"JdwillmsenMinecraftWorld" + n: '{{ printf "%.0f" $value }}'
        for n in ("ChunksLost", "ChunkCountDropped", "CorruptionReported", "ArchiveShrank",
                  "ArchiveChunksDropped")}
assert got == want, got
PY

# The Loki rule's expression is LogQL, which promtool cannot run. Its
# annotations are the same templates either way, so they are rendered over a
# stand-in expression to check the number the relay will read.
helm template minecraft-fwb "$here/charts/minecraft-fwb" \
  --namespace jdwillmsen-prd \
  -f "$here/charts/minecraft-fwb/values.yaml" \
  | python3 -c "
import sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'ConfigMap' and doc['metadata']['name'].endswith('-world-integrity-loki-rules'):
        groups = yaml.safe_load(doc['data']['minecraft-fwb-world-integrity.yaml'])
        rule = groups['groups'][0]['rules'][0]
        rule['expr'] = 'sum(stand_in_lines) > 0'
        print(yaml.safe_dump({'groups': [{'name': 'loki-stand-in', 'rules': [rule]}]}, sort_keys=False))
" > "$work/loki-rules.yaml"
[ -s "$work/loki-rules.yaml" ] || fail "could not extract the world-integrity Loki rule from the chart"

cat > "$work/tests-loki.yaml" <<'EOF'
rule_files:
  - loki-rules.yaml
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
      - series: 'stand_in_lines'
        values: '3+0x5'
    alert_rule_test:
      - eval_time: 3m
        alertname: JdwillmsenMinecraftWorldCorruptionLogged
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB logged world database corruption"
              value: "3"
              description: "3 corruption line(s) from the server in the last 5m. The repair the server runs next drops whatever it cannot find, so a clean start afterwards is not a healthy world. Stop the backup before it rotates the last good archive away, then measure the loss with the map's chunk count. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
EOF
( cd "$work" && promtool test rules tests-loki.yaml ) || fail "the Loki corruption annotation test did not pass"

# The expression the archive alert shipped with, kept here and nowhere else: it
# is the control for the baseline-reset case below and must never be a rule
# this repo deploys. The only edit is the job name, which follows the release
# name the chart is rendered under above.
cat > "$work/legacy.yaml" <<'EOF'
groups:
  - name: legacy-world-archive
    rules:
      - alert: LegacyWorldArchiveShrank
        expr: |
          (
            backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"}
              < quantile_over_time(0.5, backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"}[7d]) * 0.98
          )
          and (backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"} > 0)
          and (backup_state_reported{backup_job="minecraft-fwb-backup", artifact="world"} == 1)
        for: 15m
        labels:
          severity: critical
      - alert: CrossPodWorldArchiveShrank
        expr: |
          (
            max by (backup_job) (backup_last_artifact_bytes{backup_job="minecraft-fwb-backup"})
              < max by (backup_job) (quantile_over_time(0.5, backup_last_artifact_bytes{backup_job="minecraft-fwb-backup"}[7d])) * 0.98
          )
          and max by (backup_job) (backup_last_artifact_bytes{backup_job="minecraft-fwb-backup"}) > 0
          and max by (backup_job) (backup_state_reported{backup_job="minecraft-fwb-backup"}) == 1
        for: 15m
        labels:
          severity: critical
      - alert: PerPodWorldArchiveShrank
        expr: |
          max by (namespace, backup_job, artifact) (
            (
              max by (namespace, backup_job, artifact) (quantile_over_time(0.5, backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"}[7d]))
                - on (namespace, backup_job, artifact) group_right
              backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"}
            )
            and on (namespace, backup_job, artifact, instance, pod)
              (backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"}
                < on (namespace, backup_job, artifact) group_left
                max by (namespace, backup_job, artifact) (quantile_over_time(0.5, backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"}[7d])) * 0.98)
            and on (namespace, backup_job, artifact, instance, pod)
              (backup_last_artifact_bytes{backup_job="minecraft-fwb-backup", artifact="world"} > 0)
            and on (namespace, backup_job, artifact, instance, pod)
              (backup_state_reported{backup_job="minecraft-fwb-backup", artifact="world"} == 1)
          )
        for: 15m
        labels:
          severity: critical
EOF

# The chunk, corruption and census cases. Evaluated every minute because that
# is the scrape interval of the map's metrics endpoint, and because the point of
# the lost-chunk rule is that it fires at the first evaluation after a loss
# rather than some number of minutes later.
#
# A timestamp series counting 60 per minute reads back the evaluation time in
# seconds, so `time() - series` is zero: a measurement taken right now. Holding
# it at 0 instead makes that difference the evaluation time, i.e. arbitrarily
# stale.
cat > "$work/tests-chunks.yaml" <<'EOF'
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  # The 2026-10-02 loss, in the numbers it actually had: 4,753 overworld,
  # 1,413 nether and 294 end. The census lands at minute 15 and the alert is
  # expected at minute 15, not at minute 20 -- there is no `for:` to wait out,
  # which is the whole requirement.
  - interval: 1m
    name: a chunk that disappears pages at the first evaluation after the census
    input_series:
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '0+0x14 4753+0x45'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="nether",instance="10.244.6.148:9090"}'
        values: '0+0x14 1413+0x45'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="end",instance="10.244.6.148:9090"}'
        values: '0+0x14 294+0x45'
    alert_rule_test:
      - eval_time: 14m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts: []
      - eval_time: 15m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB has lost 6460 world chunks"
              value: "6460"
              description: "The map's census found 6460 chunks that this world has held before. A Bedrock world never deletes a chunk in normal play, so treat this as data loss until proven otherwise, and do not let tonight's backup rotate away the last good archive. This does not clear when the server generates the ground again -- it comes back empty -- only when an operator accepts the world as it is. The dimension split and the block coordinates are on the world integrity dashboard and in the map pod's log. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  # THE REGRESSION CASE FOR THE WINDOW.
  #
  # The map pod goes away five minutes after reporting the loss -- an OOM kill
  # during the render that follows the census, a node drain, a chart sync. The
  # gauges go with it, and an expression that read them instantaneously would
  # resolve the page at the moment the only evidence disappeared. Replacing the
  # window with a `for:` of any length turns this case red.
  - interval: 1m
    name: the map pod taking the gauges away does not resolve the page
    input_series:
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '0+0x14 4753+0x5'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="nether",instance="10.244.6.148:9090"}'
        values: '0+0x14 1413+0x5'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="end",instance="10.244.6.148:9090"}'
        values: '0+0x14 294+0x5'
    alert_rule_test:
      # Twenty minutes after the last sample the series has been absent four
      # times longer than Prometheus' staleness delta, and the alert is still up.
      - eval_time: 40m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB has lost 6460 world chunks"
              value: "6460"
              description: "The map's census found 6460 chunks that this world has held before. A Bedrock world never deletes a chunk in normal play, so treat this as data loss until proven otherwise, and do not let tonight's backup rotate away the last good archive. This does not clear when the server generates the ground again -- it comes back empty -- only when an operator accepts the world as it is. The dimension split and the block coordinates are on the world integrity dashboard and in the map pod's log. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      # Past the window. Nothing has measured the world for half an hour, which
      # is JdwillmsenMinecraftWorldNotCensused's to say, not this rule's.
      - eval_time: 47m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts: []

  # THE REGRESSION CASE FOR READING THE RIGHT GAUGE.
  #
  # The hole is walked through. Bedrock regenerates the chunks from the seed as
  # empty terrain, so mcmap_world_chunks_missing falls back to zero while
  # mcmap_world_chunks_lost stays up -- the ground is back and everything built
  # on it is not. Pointing this rule at `missing` makes the page resolve itself
  # here, on a world that has permanently lost what was there.
  - interval: 1m
    name: the server regenerating the ground does not resolve the page
    input_series:
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '4753+0x60'
      - series: 'mcmap_world_chunks_missing{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '4753+0x29 0+0x30'
      - series: 'mcmap_world_chunks{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '123279+0x29 128032+0x30'
    alert_rule_test:
      - eval_time: 55m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB has lost 4753 world chunks"
              value: "4753"
              description: "The map's census found 4753 chunks that this world has held before. A Bedrock world never deletes a chunk in normal play, so treat this as data loss until proven otherwise, and do not let tonight's backup rotate away the last good archive. This does not clear when the server generates the ground again -- it comes back empty -- only when an operator accepts the world as it is. The dimension split and the block coordinates are on the world integrity dashboard and in the map pod's log. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      # The count is back to where it was, so the count rule is right to let go;
      # the loss rule is the one that has to hold on.
      - eval_time: 55m
        alertname: JdwillmsenMinecraftWorldChunkCountDropped
        exp_alerts: []

  # A world being played in. The count rises every census, nothing is missing,
  # and the measurement is current: all three rules have nothing to say. This
  # is the case a baseline built from a minimum over a window would page on,
  # every time anyone explored.
  - interval: 1m
    name: a world that is only growing pages nothing
    input_series:
      - series: 'mcmap_world_chunks{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '128032+1x60'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '0+0x60'
      - series: 'mcmap_world_census_last_success_timestamp_seconds{namespace="jdwillmsen-prd",instance="10.244.6.148:9090"}'
        values: '0+60x60'
    alert_rule_test:
      - eval_time: 55m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts: []
      - eval_time: 55m
        alertname: JdwillmsenMinecraftWorldChunkCountDropped
        exp_alerts: []
      - eval_time: 55m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts: []

  # The count rule's reason for existing. The map's ledger lives on its volume,
  # so a fresh or restored volume leaves it with no memory: the first census on
  # a damaged world reports nothing missing, because it has nothing to compare
  # against. The count is then the only evidence, and it is below its own
  # recent maximum.
  - interval: 1m
    name: a count that falls pages even when the ledger has nothing to compare against
    input_series:
      - series: 'mcmap_world_chunks{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '128032+0x59 123279+0x30'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '0+0x90'
    alert_rule_test:
      - eval_time: 59m
        alertname: JdwillmsenMinecraftWorldChunkCountDropped
        exp_alerts: []
      # Inside `for: 5m`. Pending, not firing.
      - eval_time: 62m
        alertname: JdwillmsenMinecraftWorldChunkCountDropped
        exp_alerts: []
      - eval_time: 70m
        alertname: JdwillmsenMinecraftWorldChunkCountDropped
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB holds fewer world chunks than it recently did"
              value: "4753"
              description: "The world holds 4753 fewer chunks than its own maximum over the last 24h. A played-in Bedrock world only gains chunks. This fires instead of the lost-chunk alert when the map has no ledger to compare against -- a fresh map volume, or one that was restored -- so the count is the only evidence. It also fires after a deliberate restore to an older backup, which is a real statement about the world and clears once the baseline window rolls past it. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      # Nothing is missing against the ledger, so the other rule is right to
      # stay quiet. The two are not redundant; they answer different questions.
      - eval_time: 70m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts: []

  # THE SAME SHAPE AS THE ARCHIVE BUG, ASSERTED NOT TO RECUR.
  #
  # The map pod is replaced at minute 40 and comes back on a fresh volume with
  # a short world. The new pod is a new series, so a baseline taken after the
  # aggregation would be the damaged count vouching for itself. Taking each
  # series' own maximum first means the pod that saw the full world still
  # supplies the number.
  - interval: 1m
    name: a map pod replacement does not let a damaged world become its own baseline
    input_series:
      - series: 'mcmap_world_chunks{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '128032+0x39'
      - series: 'mcmap_world_chunks{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.7.31:9090"}'
        values: '_x40 123279+0x30'
    alert_rule_test:
      # The old pod's last sample is still inside the staleness delta, so both
      # series answer and the larger is the current count.
      - eval_time: 44m
        alertname: JdwillmsenMinecraftWorldChunkCountDropped
        exp_alerts: []
      - eval_time: 52m
        alertname: JdwillmsenMinecraftWorldChunkCountDropped
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB holds fewer world chunks than it recently did"
              value: "4753"
              description: "The world holds 4753 fewer chunks than its own maximum over the last 24h. A played-in Bedrock world only gains chunks. This fires instead of the lost-chunk alert when the map has no ledger to compare against -- a fresh map volume, or one that was restored -- so the count is the only evidence. It also fires after a deliberate restore to an older backup, which is a real statement about the world and clears once the baseline window rolls past it. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  # The server's own report, and the reason its window is six hours. The
  # run-time form of this line shuts the server down; the bridge is a sidecar
  # in that pod, so the gauge is gone within a minute of the only evidence
  # appearing, and the replacement pod reports a clean zero.
  - interval: 1m
    name: a corruption line keeps paging across the restart it causes
    input_series:
      - series: 'mc_console_bridge_world_corruption_detected{namespace="jdwillmsen-prd",instance="10.244.5.10:9102"}'
        values: '0+0x9 1+0x5'
      - series: 'mc_console_bridge_world_corruption_detected{namespace="jdwillmsen-prd",instance="10.244.5.11:9102"}'
        values: '_x20 0+0x400'
    alert_rule_test:
      - eval_time: 5m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts: []
      - eval_time: 12m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB reported its world database corrupt"
              value: "1"
              description: "The server logged either \"status NOT OK(Corruption: N missing files)\" at world open or \"Level corruption detected\" at run time within the last 6h. The repair it runs afterwards drops the records it cannot find, so the server coming back up is not the world being intact. Check the map's chunk count for how much went, and stop the backup before it rotates the last good archive away. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      # Two hours later the pod that saw the line is long gone and its
      # replacement is reporting zero. Still paging.
      - eval_time: 120m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB reported its world database corrupt"
              value: "1"
              description: "The server logged either \"status NOT OK(Corruption: N missing files)\" at world open or \"Level corruption detected\" at run time within the last 6h. The repair it runs afterwards drops the records it cannot find, so the server coming back up is not the world being intact. Check the map's chunk count for how much went, and stop the backup before it rotates the last good archive away. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      # Past the window, with a bridge that has reported clean the whole time.
      # Pinned so that widening the window stays a deliberate edit.
      - eval_time: 376m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts: []

  # A bridge that has never seen corruption says so, rather than saying
  # nothing: the rule must not read a healthy gauge as a raised one.
  - interval: 1m
    name: a clean bridge does not page
    input_series:
      - series: 'mc_console_bridge_world_corruption_detected{namespace="jdwillmsen-prd",instance="10.244.5.10:9102"}'
        values: '0+0x60'
    alert_rule_test:
      - eval_time: 55m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts: []

  # The value the relay compares. A further corruption line has to read as more
  # than the first, and the replacement bridge's empty count must not take the
  # higher number back.
  - interval: 1m
    name: a further corruption line raises the reported value
    input_series:
      - series: 'mc_console_bridge_world_corruption_detected{namespace="jdwillmsen-prd",instance="10.244.5.10:9102"}'
        values: '1+0x30'
      - series: 'mc_console_bridge_world_corruption_lines_total{namespace="jdwillmsen-prd",instance="10.244.5.10:9102"}'
        values: '1+0x9 3+0x20'
      - series: 'mc_console_bridge_world_corruption_detected{namespace="jdwillmsen-prd",instance="10.244.5.11:9102"}'
        values: '_x31 0+0x30'
      - series: 'mc_console_bridge_world_corruption_lines_total{namespace="jdwillmsen-prd",instance="10.244.5.11:9102"}'
        values: '_x31 0+0x30'
    alert_rule_test:
      - eval_time: 5m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB reported its world database corrupt"
              value: "1"
              description: "The server logged either \"status NOT OK(Corruption: N missing files)\" at world open or \"Level corruption detected\" at run time within the last 6h. The repair it runs afterwards drops the records it cannot find, so the server coming back up is not the world being intact. Check the map's chunk count for how much went, and stop the backup before it rotates the last good archive away. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 15m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB reported its world database corrupt"
              value: "3"
              description: "The server logged either \"status NOT OK(Corruption: N missing files)\" at world open or \"Level corruption detected\" at run time within the last 6h. The repair it runs afterwards drops the records it cannot find, so the server coming back up is not the world being intact. Check the map's chunk count for how much went, and stop the backup before it rotates the last good archive away. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 50m
        alertname: JdwillmsenMinecraftWorldCorruptionReported
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB reported its world database corrupt"
              value: "3"
              description: "The server logged either \"status NOT OK(Corruption: N missing files)\" at world open or \"Level corruption detected\" at run time within the last 6h. The repair it runs afterwards drops the records it cannot find, so the server coming back up is not the world being intact. Check the map's chunk count for how much went, and stop the backup before it rotates the last good archive away. Restore procedure: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  # The measurement stopping entirely. Every other rule here is a comparison,
  # and a comparison never matches a series nobody is producing, so without
  # this arm a map that cannot read the world reads as the healthiest state of
  # all.
  - interval: 1m
    name: a census metric that is not there at all is noticed
    input_series: []
    alert_rule_test:
      - eval_time: 10m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts: []
      - eval_time: 20m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts:
          - exp_labels:
              severity: warning
              tenant: jdwillmsen
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB world chunks are not being counted"
              description: "No chunk census has succeeded for more than 2h, or the metric is gone entirely, so the chunk-loss alerts cannot fire whatever the world is doing. The census runs inside the map pod after each snapshot, so this usually means the map or the console bridge is down rather than the world. mcmap_world_census_failures_total and the map pod's log say which."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  # A map pod restart. The new pod exports zero until its first count, which
  # can be a quarter of an hour away when it starts inside a quiet window. The
  # pod it replaced counted minutes before, so nothing is stale and this must
  # stay quiet for longer than the rule's `for`.
  - interval: 1m
    name: a restarted map that has not counted yet is not a stale census
    input_series:
      - series: 'mcmap_world_census_last_success_timestamp_seconds{namespace="jdwillmsen-prd",instance="10.244.6.148:9090"}'
        values: '_x100 6000+0x50 stale'
      - series: 'mcmap_world_census_last_success_timestamp_seconds{namespace="jdwillmsen-prd",instance="10.244.6.201:9090"}'
        values: '_x151 0+0x19 10200+0x40'
    alert_rule_test:
      - eval_time: 169m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts: []
      - eval_time: 200m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts: []

  # The other shape: the metric is published and frozen. The map holds its last
  # successful census time rather than clearing it, so a census that keeps
  # failing leaves a number that no longer describes the world.
  - interval: 1m
    name: a census timestamp that stops advancing is noticed
    input_series:
      - series: 'mcmap_world_census_last_success_timestamp_seconds{namespace="jdwillmsen-prd",instance="10.244.6.148:9090"}'
        values: '0+0x140'
    alert_rule_test:
      # An hour stale. Inside the quiet windows the map legitimately leaves the
      # world alone for 80 minutes, so this must not page.
      - eval_time: 60m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts: []
      # Two hours and ten minutes: past the bound, inside the `for`.
      - eval_time: 130m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts: []
      - eval_time: 140m
        alertname: JdwillmsenMinecraftWorldNotCensused
        exp_alerts:
          - exp_labels:
              severity: warning
              tenant: jdwillmsen
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB world chunks are not being counted"
              description: "No chunk census has succeeded for more than 2h, or the metric is gone entirely, so the chunk-loss alerts cannot fire whatever the world is doing. The census runs inside the map pod after each snapshot, so this usually means the map or the console bridge is down rather than the world. mcmap_world_census_failures_total and the map pod's log say which."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
EOF

( cd "$work" && promtool test rules tests-chunks.yaml ) || fail "chunk, corruption and census alert tests did not pass"

# The dashboard's top-row stats, which answer the same questions the rules do
# and can be wrong in their own way. A stat panel shows the last value in its
# time range, so an expression that returns nothing once its series goes stale
# leaves the panel showing whatever it last computed, in whatever colour that
# was. The expressions are read out of the rendered dashboard for the same
# reason the rules are.
panel_expr() {
  helm template minecraft-fwb "$here/charts/minecraft-fwb" \
    --namespace jdwillmsen-prd \
    -f "$here/charts/minecraft-fwb/values.yaml" \
    | python3 -c "
import json, sys, yaml
for doc in yaml.safe_load_all(sys.stdin):
    if doc and doc.get('kind') == 'ConfigMap' and doc['metadata']['name'].endswith('-world-integrity-dashboard'):
        for board in doc['data'].values():
            for panel in json.loads(board)['panels']:
                if panel.get('title') == sys.argv[1]:
                    print(panel['targets'][0]['expr'])
" "$1"
}
census_age_expr="$(panel_expr 'Last census')"
[ -n "$census_age_expr" ] || fail "could not read the Last census expression from the rendered dashboard"
case "$census_age_expr" in *"'"*) fail "the Last census expression holds a single quote and cannot be embedded below" ;; esac
lost_stat_expr="$(panel_expr 'Chunks lost')"
[ -n "$lost_stat_expr" ] || fail "could not read the Chunks lost expression from the rendered dashboard"
case "$lost_stat_expr" in *"'"*) fail "the Chunks lost expression holds a single quote and cannot be embedded below" ;; esac

cat > "$work/tests-dashboard.yaml" <<EOF
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  # The stat says it is the number the page reads, so it has to move with the
  # page. The loss lands at minute 15 and is acknowledged at minute 30: the
  # gauge is zero from then on while the alert holds for its window, and a
  # stat reading the bare gauge would say 0 beside a firing critical.
  - interval: 1m
    name: the lost-chunk stat shows the number the page is firing on
    input_series:
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="overworld",instance="10.244.6.148:9090"}'
        values: '0x14 4753x14 0x60'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="nether",instance="10.244.6.148:9090"}'
        values: '0x14 1413x14 0x60'
      - series: 'mcmap_world_chunks_lost{namespace="jdwillmsen-prd",dimension="end",instance="10.244.6.148:9090"}'
        values: '0x14 294x14 0x60'
      - series: 'mcmap_world_census_last_success_timestamp_seconds{namespace="jdwillmsen-prd",instance="10.244.6.148:9090"}'
        values: '0+60x90'
    alert_rule_test:
      - eval_time: 40m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
            exp_annotations:
              summary: "Minecraft FWB has lost 6460 world chunks"
              value: "6460"
              description: "The map's census found 6460 chunks that this world has held before. A Bedrock world never deletes a chunk in normal play, so treat this as data loss until proven otherwise, and do not let tonight's backup rotate away the last good archive. This does not clear when the server generates the ground again -- it comes back empty -- only when an operator accepts the world as it is. The dimension split and the block coordinates are on the world integrity dashboard and in the map pod's log. Restore procedure: charts/minecraft-fwb/README.md, \\"World chunk loss\\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 60m
        alertname: JdwillmsenMinecraftWorldChunksLost
        exp_alerts: []
    promql_expr_test:
      - expr: '${lost_stat_expr}'
        eval_time: 40m
        exp_samples:
          - labels: '{}'
            value: 6460
      - expr: '${lost_stat_expr}'
        eval_time: 60m
        exp_samples:
          - labels: '{}'
            value: 0
  # The map exports for half an hour and then stops. The age has to keep
  # climbing through the threshold; an expression reading only the current
  # sample returns nothing from minute 36 on, and the panel then holds the
  # last age it drew, a few seconds, in green.
  - interval: 1m
    name: the census age keeps climbing after the map stops exporting
    input_series:
      - series: 'mcmap_world_census_last_success_timestamp_seconds{namespace="jdwillmsen-prd",instance="10.244.6.148:9090"}'
        values: '0+60x30 stale'
    promql_expr_test:
      - expr: '${census_age_expr}'
        eval_time: 20m
        exp_samples:
          - labels: '{}'
            value: 0
      - expr: '${census_age_expr}'
        eval_time: 3h
        exp_samples:
          - labels: '{}'
            value: 9000
EOF

( cd "$work" && promtool test rules tests-dashboard.yaml ) || fail "dashboard expression tests did not pass"

# The dashboard panel draws the archive rule's threshold, and the runbook sends
# people to it, so the two expressions have to stay one.
helm template minecraft-fwb "$here/charts/minecraft-fwb" \
  --namespace jdwillmsen-prd \
  -f "$here/charts/minecraft-fwb/values.yaml" \
  --show-only templates/world-integrity-dashboard.yaml \
  | python3 -c '
import json, sys, yaml
board = next(iter(yaml.safe_load(sys.stdin)["data"].values()))
panel = next(p for p in json.loads(board)["panels"] if p.get("title") == "World archive against its weekly median")
rule = next(r for g in yaml.safe_load(open(sys.argv[1]))["groups"] for r in g["rules"] if r.get("alert") == "JdwillmsenMinecraftWorldArchiveShrank")
squash = lambda text: "".join(text.split())
threshold = squash(rule["expr"]).split("<on(namespace,backup_job,artifact)group_left", 1)[1].split(")andon(", 1)[0]
assert squash(panel["targets"][1]["expr"]) == threshold, "the panel draws another threshold than the alert uses"
' "$work/rules.yaml" || fail "the archive panel does not match the archive rule"

# The loss that has been paged for was in one archive, and a `for:` of a few
# minutes would page on a reading that has not settled. Nothing else here
# evaluates soon enough after a loss to notice it being shortened.
cat > "$work/tests-archive-hold.yaml" <<'EOF'
rule_files:
  - rules.yaml
evaluation_interval: 4m
tests:
  - interval: 4m
    name: a smaller archive is still pending 8 minutes after it appears
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 370000000+0x14'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2534'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="pending"})'
        eval_time: 168h8m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"})'
        eval_time: 168h16m
        exp_samples: [{value: 1}]
    alert_rule_test:
      - eval_time: 168h8m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
EOF
( cd "$work" && promtool test rules tests-archive-hold.yaml ) || fail "the archive alert pages sooner than its hold"

# The archive cases. The rule looks back seven days, so a fixture has to carry a
# week of continuous samples: anything sparser than Prometheus' 5m lookback
# delta goes stale between points and the rule silently evaluates against
# nothing. Four-minute samples, evaluated every fifteen, which is the rule's own
# `for` and keeps a 170-hour fixture to a few hundred evaluations.
#
# The sizes are archives this backup actually produced, not invented numbers:
# the question this rule got wrong is which real movements are losses.
cat > "$work/tests-archive.yaml" <<'EOF'
rule_files:
  - rules.yaml
  - legacy.yaml
evaluation_interval: 15m
tests:
  # THE BASELINE-RESET CASE.
  #
  # A week of archives at 759,548,865 bytes, then the 2026-10-02 loss brings the
  # next one in at 730,898,848 -- 3.8% down -- at the same moment the exporter
  # pod is replaced. That coincidence is not contrived: the exporter is restarted
  # by the same chart syncs that follow an incident, and it is what actually
  # happened.
  #
  # The new pod is a new series whose entire history is the small value, so the
  # old expression compares it against itself and cannot be true. The control
  # rule asserts exactly that, at every time the real rule is firing.
  - interval: 4m
    name: an exporter pod replacing itself at the moment of a loss does not reset the baseline
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.6.162:9101"}'
        values: '759548865+0x2519'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.6.162:9101"}'
        values: '1+0x2519'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.139:9101"}'
        values: '_x2520 730898848+0x735'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.139:9101"}'
        values: '_x2520 1+0x735'
    # The new pod's history soon outweighs what it replaced, so the old sizes
    # must keep counting long after the move or the loss ages into the baseline.
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"})'
        eval_time: 171h
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"})'
        eval_time: 192h
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"})'
        eval_time: 216h
        exp_samples: [{value: 1}]
    alert_rule_test:
      # The outgoing pod's last sample is still inside the staleness delta, so
      # the largest current report is the old, correct size.
      - eval_time: 168h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      # The new pod's small value is matched with its own state from its first
      # sample, so `for: 15m` counts from there and not from the old pod going
      # stale.
      - eval_time: 168h15m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "28650017"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "28650017"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      # The control. This is the expression the alert shipped with, on the same
      # fixture, saying nothing at the two times above and at the time the real
      # rule is firing.
      - eval_time: 168h30m
        alertname: LegacyWorldArchiveShrank
        exp_alerts: []
      - eval_time: 168h45m
        alertname: LegacyWorldArchiveShrank
        exp_alerts: []

  # THE FALSE POSITIVE THE MEDIAN BASELINE EXISTS FOR, carried over with the
  # rule so that re-homing it into this chart does not quietly lose its cases.
  #
  # Seven consecutive archives across a LevelDB compaction. The sixth caught
  # both generations of the tables being merged on disk and came out 2.6% larger
  # than the fifth; the seventh held one generation and read 2.7% under that
  # peak, which is what paged critical for a day over a world that had lost
  # nothing. Against the median the seventh is not a drop at all.
  - interval: 4m
    name: an archive that shrank only against a compaction-inflated peak does not page
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '394585604+0x359 394387039+0x359 394481069+0x359 398803255+0x359 399655669+0x359 410041241+0x359 398973244+0x359'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1+0x2519'
    alert_rule_test:
      - eval_time: 140h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 150h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 167h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []

  # THE TRUE POSITIVE THE BASELINE MUST NOT COST.
  #
  # 2026-08-30: 394,585,604 -> 372,064,563, restored before the next backup ran.
  # It lived in exactly one archive, which is why "require the shrink to persist
  # across two archives" was rejected -- it would have bought silence on the
  # compaction above by going silent on this.
  - interval: 4m
    name: a single archive 5.5% under the weekly median still pages critical
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '386039110+0x359 386049005+0x359 391234063+0x359 391368573+0x359 392504624+0x359 393604306+0x359 394585604+0x359 372064563+0x59'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1+0x2579'
    alert_rule_test:
      # The loss lands here. Inside `for: 15m`.
      - eval_time: 168h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "19304010"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  - interval: 4m
    name: a deeper shrink raises the reported value
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '400000000+0x2519 380000000+0x29 340000000+0x29'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1+0x2579'
    alert_rule_test:
      - eval_time: 169h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "20000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 171h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "60000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  - interval: 4m
    name: two exporter pods up, a good reading on one does not hide a loss on the other
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="old"}'
        values: '400000000+0x2579'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="old"}'
        values: '1+0x2579'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="new"}'
        values: '_x2520 370000000+0x59'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="new"}'
        values: '_x2520 1+0x59'
    alert_rule_test:
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "30000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 168h30m
        alertname: CrossPodWorldArchiveShrank
        exp_alerts: []

  - interval: 4m
    name: a new exporter pod with placeholder zeros does not interrupt a page
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="old"}'
        values: '400000000+0x2519 370000000+0x59'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="old"}'
        values: '1+0x2579'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="new"}'
        values: '_x2540 0+0x39'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="new"}'
        values: '_x2540 0+0x39'
    alert_rule_test:
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "30000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 170h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "30000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  - interval: 4m
    name: an archive frozen for 60h by missed backups does not hide the loss after it
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '394585604+0x359 394387039+0x359 394481069+0x359 398803255+0x359 399655669+0x359 400041241+0x899 378038973+0x89'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2789'
    alert_rule_test:
      - eval_time: 170h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 180h8m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 180h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "21190489"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 185h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "21190489"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  - interval: 4m
    name: a missed backup holds the last size and does not page
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '394585604+0x359 394387039+0x359 394481069+0x359 398803255+0x359 399655669+0x359 400041241+0x359 400973244+0x359 400973244+0x719'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x3239'
    alert_rule_test:
      - eval_time: 180h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 214h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []

  - interval: 4m
    name: a 25% loss that persists across two archives pages throughout
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 300000000+0x719'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x3239'
    alert_rule_test:
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "100000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 192h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "100000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"
      - eval_time: 200h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "100000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  # A size is judged only beside the state its own exporter pod reports. Here a
  # quarter of the world is gone, but the only state gauge is another pod's.
  - interval: 4m
    name: a size gauge with no state gauge of its own does not page
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '400000000+0x2519 300000000+0x719'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.6.58:9101"}'
        values: '1+0x3239'
    alert_rule_test:
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []

  # 1.9% under the week's median is inside the tolerance. The other cases all
  # sit far enough from it that loosening the threshold to the median itself
  # would pass them.
  - interval: 4m
    name: a dip of under 2% does not page
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '400000000+0x2519 392400000+0x719'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1+0x3239'
    alert_rule_test:
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 171h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []

  # A producer that has not reported is not a world that shrank. The exporter
  # came up with no state and published placeholder zeros for 19h on 2026-08-27;
  # zero against a week of real archives is a 100% drop. BackupStateNeverReported
  # owns that, which is what the state guard defers to.
  - interval: 4m
    name: placeholder zeros from an exporter with no state do not page this rule
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '394585604+0x359 394387039+0x359 394481069+0x359 398803255+0x359 399655669+0x359 400041241+0x359 400973244+0x359 0+0x284'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1+0x2519 0+0x284'
    alert_rule_test:
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 180h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []

  # With two pods reporting side by side, the larger of them is the
  # baseline: the smaller would call the low reading normal, and a total would
  # double the world.
  - interval: 4m
    name: of two exporter pods reporting side by side the larger sets the baseline
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="one"}'
        values: '400000000+0x385'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="one"}'
        values: '1+0x385'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="two"}'
        values: '370000000+0x385'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="two"}'
        values: '1+0x385'
    alert_rule_test:
      - eval_time: 24h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "30000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  # A read state beside a size of zero is an empty archive, which
  # BackupArtifactEmpty pages for.
  - interval: 4m
    name: an empty archive does not page this rule as well
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 0+0x59'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2579'
    alert_rule_test:
      - eval_time: 168h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []
      - eval_time: 170h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []

  # The value is the shortfall against the same baseline that decides the page,
  # so placeholder zeros are left out of it too.
  - interval: 4m
    name: days of placeholder zeros do not change the reported shortfall
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x719 0+0x899 300000000+0x29'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x719 0+0x899 1+0x29'
    alert_rule_test:
      - eval_time: 108h30m
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              tenant: jdwillmsen
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup is smaller than its recent typical size"
              value: "100000000"
              description: "The newest world archive is more than 2% smaller than the middle size of the past 7d. Treat it as data loss until shown otherwise. First suspend the CronJob minecraft-fwb-backup so the next run cannot rotate a good archive away. Then look for \"Corruption: N missing files\" in the server log and check the map's chunk count. If both are clean, compare the two backups' save-time file lists: a compaction rewrites tables at about the same total size, a loss removes them. This page stops by itself within about half of that window even if nothing was repaired. Steps: charts/minecraft-fwb/README.md, \"World chunk loss\"."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/charts/minecraft-fwb/README.md#world-chunk-loss"

  # A steady week with nothing wrong, so that "fires" above is a statement about
  # the fixture rather than about the rule being unconditional.
  - interval: 4m
    name: a week of archives at their own median pages nothing
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '400000000+0x2519'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1+0x2519'
    alert_rule_test:
      - eval_time: 168h
        alertname: JdwillmsenMinecraftWorldArchiveShrank
        exp_alerts: []

  # The nightly archive could not hold the server (quiesced=0): one is enough.
  # It resolves when the next night's archive is quiesced again.
  - interval: 15m
    name: one unquiesced archive pages and the next quiesced one clears it
    input_series:
      - series: 'backup_last_artifact_quiesced{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1x15 0x95 1x40'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1x150'
    alert_rule_test:
      - eval_time: 3h
        alertname: JdwillmsenMinecraftWorldArchiveUnquiesced
        exp_alerts: []
      - eval_time: 10h
        alertname: JdwillmsenMinecraftWorldArchiveUnquiesced
        exp_alerts:
          - exp_labels:
              severity: critical
              namespace: jdwillmsen-prd
              backup_job: minecraft-fwb-backup
              artifact: world
            exp_annotations:
              summary: "Minecraft world backup was taken while the server was writing"
              description: "The newest world archive was copied from a server that was meant to be running but could not be held, or was stopped while the copy ran (quiesced=0), so its LevelDB can be torn and may not restore. Find out why from the backup job's log (\"the hold no longer covered it\" means a pod stop released the hold) and the server's state, and keep the last quiesced archive until a quiesced one replaces it. Restore procedure: docs/minecraft-fwb-restore-runbook.md."
              runbook_url: "https://github.com/jdwillmsen/jdw-deployments/blob/main/docs/minecraft-fwb-restore-runbook.md"
      - eval_time: 32h
        alertname: JdwillmsenMinecraftWorldArchiveUnquiesced
        exp_alerts: []

  # A deliberate stop is quiesced=1 and a producer with no state is not a 0.
  - interval: 15m
    name: quiesced archives and a producer with no state do not page
    input_series:
      - series: 'backup_last_artifact_quiesced{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1x39 0x40'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.7.245:9101"}'
        values: '1x39 0x40'
    alert_rule_test:
      - eval_time: 9h
        alertname: JdwillmsenMinecraftWorldArchiveUnquiesced
        exp_alerts: []
      - eval_time: 19h
        alertname: JdwillmsenMinecraftWorldArchiveUnquiesced
        exp_alerts: []
EOF

( cd "$work" && promtool test rules tests-archive.yaml ) || fail "world-archive alert tests did not pass"

# How long the rule waits needs its own file: at the 15m interval above, a `for`
# of a few minutes and one of fifteen reach firing on the same evaluation.
cat > "$work/tests-archive-pending.yaml" <<'EOF'
rule_files:
  - rules.yaml
evaluation_interval: 4m
tests:
  - interval: 4m
    name: a smaller archive waits out a short dip before it pages
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.6.162:9101"}'
        values: '759548865+0x2519 730898848+0x15'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="10.244.6.162:9101"}'
        values: '1+0x2535'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="pending"})'
        eval_time: 168h8m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"})'
        eval_time: 168h16m
        exp_samples: [{value: 1}]
EOF

( cd "$work" && promtool test rules tests-archive-pending.yaml ) || fail "world-archive pending-time tests did not pass"

# The baseline is where the two forms differ: one median of the pods merged,
# against a median per pod with the largest winning. PerPod is the second, kept
# as the control. Each series runs to 504h, which is two weeks past the event at
# 168h and past the last time either form is still firing, so a duration stated
# here is where the page ended and not where the fixture did.
cat > "$work/tests-archive-baseline.yaml" <<'EOF'
rule_files:
  - rules.yaml
  - legacy.yaml
evaluation_interval: 4m
tests:
  - interval: 4m
    name: ordinary growth across a pod change pages neither form
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 401000000+0x359 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x359 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2879 402000000+0x1799 404000000+0x2879 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2879 1+0x1799 1+0x2879 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 192h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 240h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 400h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 192h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 240h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 400h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: compaction on a new pod first day pages only the per-pod form, for 23h
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 410400000+0x359 399300000+0x4679 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 1+0x359 1+0x4679 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 192h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 204h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 240h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 288h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 192h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 215h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 216h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a short-lived pod that saw only an inflated archive held the per-pod form for 7 days
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 410400000+0x14 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 1+0x14 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="c"}'
        values: '_x2534 399300000+0x5024 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="c"}'
        values: '_x2534 1+0x5024 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 169h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 181h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 217h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 265h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 169h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 336h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 337h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a pod change just before compaction settles held the per-pod form for 7 days
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 410400000+0x359 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 1+0x359 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="c"}'
        values: '_x2879 399300000+0x4679 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="c"}'
        values: '_x2879 1+0x4679 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 192h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 204h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 240h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 288h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 192h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 359h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 360h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a large loss with no pod change pages both until the median absorbs it
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 300000000+0x5039 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x5039 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a small loss of 2.5% pages both the same
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 390000000+0x5039 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x5039 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a loss with a pod change 0h later stops at 84h, not 168h
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 300000000+0x5039 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 1+0x5039 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 335h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 336h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a loss with a pod change 24h later stops at 84h, not 144h
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 300000000+0x359 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x359 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2879 300000000+0x4679 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2879 1+0x4679 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 311h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 312h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a loss with a pod change 48h later stops at 84h, not 120h
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 300000000+0x719 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x719 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x3239 300000000+0x4319 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x3239 1+0x4319 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 287h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 288h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a loss with a pod change 72h later stops at 84h, not 96h
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 300000000+0x1079 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x1079 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x3599 300000000+0x3959 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x3599 1+0x3959 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 251h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 252h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 263h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 264h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: the one miss, a new pod reads higher and the drop is under 2% of the week
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 412000000+0x719 398000000+0x4319 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 1+0x719 1+0x4319 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 216h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 228h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 264h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 312h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 216h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 263h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: days of placeholder zeros after a pod change do not hide the loss that follows
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 stale'
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 0+0x1349 300000000+0x3689 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="b"}'
        values: '_x2519 0+0x1349 1+0x3689 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 240h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 258h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 258h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: no size metric pages neither form
    input_series:
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x5039 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 200h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 200h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: no state metric pages neither form
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 300000000+0x5039 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 200h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 168h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 200h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
  - interval: 4m
    name: a metric that disappears during a loss takes the page with it
    input_series:
      - series: 'backup_last_artifact_bytes{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '400000000+0x2519 300000000+0x149 stale'
      - series: 'backup_state_reported{namespace="jdwillmsen-prd",backup_job="minecraft-fwb-backup",artifact="world",instance="a"}'
        values: '1+0x2519 1+0x149 stale'
    promql_expr_test:
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 177h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 179h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="JdwillmsenMinecraftWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 177h30m
        exp_samples: [{value: 1}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 179h30m
        exp_samples: [{value: 0}]
      - expr: 'count(ALERTS{alertname="PerPodWorldArchiveShrank",alertstate="firing"}) or vector(0)'
        eval_time: 503h30m
        exp_samples: [{value: 0}]
EOF

# promtool evaluates a file's cases one after another on one core, and these are
# by far the slowest in the repo, so each case gets its own file and four run at
# once. The expected count is written out so that a case which stops being split
# or run fails the suite instead of vanishing.
baseline_cases=15
python3 - "$work" "$baseline_cases" <<'PY' || fail "could not split the world-archive baseline tests"
import sys, yaml
work, want = sys.argv[1], int(sys.argv[2])
doc = yaml.safe_load(open(f"{work}/tests-archive-baseline.yaml"))
cases = doc.pop("tests")
assert len(cases) == want, f"expected {want} baseline cases, found {len(cases)}; update baseline_cases"
for i, case in enumerate(cases, 1):
    with open(f"{work}/tests-archive-baseline-{i}.yaml", "w") as f:
        yaml.safe_dump({**doc, "tests": [case]}, f, sort_keys=False, width=float("inf"))
PY

# The exit status goes to a file, and xargs is never handed a failure: every case
# runs and every failure is reported, in case order rather than interleaved.
# shellcheck disable=SC2016 # the inner shell expands its own argument
seq "$baseline_cases" | xargs -P 4 -I{} sh -c \
  'promtool test rules "$1.yaml" >"$1.log" 2>&1; echo "$?" >"$1.rc"' \
  sh "$work/tests-archive-baseline-{}"

baseline_failed=0
for i in $(seq "$baseline_cases"); do
  case_file="$work/tests-archive-baseline-$i"
  [ "$(cat "$case_file.rc" 2>/dev/null)" = 0 ] && continue
  echo "world-archive baseline case $i of $baseline_cases failed:"
  cat "$case_file.log" 2>/dev/null || echo "it never ran"
  baseline_failed=$((baseline_failed + 1))
done
[ "$baseline_failed" = 0 ] || fail "$baseline_failed world-archive baseline case(s) did not pass"
echo "  ok: $baseline_cases world-archive baseline cases"

echo "PASS: chunk loss pages within one census, survives the map pod going away and the server regenerating the ground, the corruption line outlives the restart it causes, a growing world pages nothing, and the archive baseline no longer resets when the exporter pod moves"
