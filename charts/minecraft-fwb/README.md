# minecraft-fwb

The FWB Minecraft Bedrock server and everything that watches it. How the chart
is deployed, how its values are organised and how to work on it all live in the
repository [README](../../README.md); this file is for the runbooks that belong
to the chart itself.

## World chunk loss

**Symptom.** One of these fires, all of them critical, all of them saying the
same thing from a different distance:

| Alert | Reads | Notices a loss within |
|---|---|---|
| `JdwillmsenMinecraftWorldCorruptionReported` | the server's own log line, through the console bridge | a minute |
| `JdwillmsenMinecraftWorldChunksLost` | the map's census of the world against every chunk it has seen | one map refresh interval (15 minutes) |
| `JdwillmsenMinecraftWorldChunkCountDropped` | the same census against its own recent maximum | one refresh interval plus 5 minutes |
| `JdwillmsenMinecraftWorldArchiveShrank` | the nightly backup archive's size against the week's median | a day. Clears on its own within about 3.5 days as the median absorbs the loss, repaired or not |
| `JdwillmsenMinecraftWorldArchiveChunksDropped` | the newest archive's chunk count against the best archive still on disk | a day, and does not clear until an archive recovers or a baseline is acknowledged ([Backup retention](#backup-retention)) |

`JdwillmsenMinecraftWorldNotCensused` is the other half of the set: it says the
census has stopped, which is the state in which neither of the two alerts that
read it, `JdwillmsenMinecraftWorldChunksLost` and
`JdwillmsenMinecraftWorldChunkCountDropped`, can fire whatever the world is
doing. The corruption and archive alerts do not read the census and still can,
at their own distances. Treat it as urgent for the same reason.

A world that is played in only gains chunks. Any of these is data loss until
proven otherwise.

One thing to know before reading the numbers: a lost chunk does not stay
absent. Bedrock generates it again from the seed as soon as a player walks
near, as empty terrain with everything built on it gone. So
`mcmap_world_chunks_missing` falls back towards zero on its own while
`mcmap_world_chunks_lost` — what the alert reads — does not. The gap between
the two on the dashboard is ground that has already been walked back over, and
it is the part a restore cannot be postponed on.

**First, stop the loss getting worse.** The nightly backup rotates archives, so
the clock on the last good copy is running:

1. Suspend the backup and the restart jobs, so tonight's backup cannot push the
   good archive out of the retention window and no job restarts the server into
   a repair.
   ```bash
   for j in backup scheduled-restart listener-watchdog hold-wedge-watchdog; do
     kubectl -n jdwillmsen-prd patch cronjob jdwillmsen-minecraft-fwb-prd-$j -p '{"spec":{"suspend":true}}'
   done
   ```
   `scheduled-restart` (16:40 UTC), `listener-watchdog` and `hold-wedge-watchdog` (every 5
   minutes) can each restart the server. So can `version-check`, which is switched off; if it is
   ever on, pause it too. The backup does not, and is paused to keep the good copy. Argo CD
   leaves the pause in place: the chart sets no `suspend` on these jobs.

   While they are paused: there are no new backups and
   `JdwillmsenMinecraftBackupMissed` stays silent; there is no daily restart; a
   server that stops listening is not restarted by itself; and a server stuck
   with saving paused is not restarted either. The pause does not stop the
   cluster restarting a server process that exits, or a merged change to the
   server's settings from rolling it, so merge none meanwhile.

   Suspending stops runs that have not started, not one already in flight. The
   run starts at 04:00 UTC and takes about three minutes; if the alert arrived
   inside it, this prints the Job's name:
   ```bash
   kubectl -n jdwillmsen-prd get cronjob jdwillmsen-minecraft-fwb-prd-backup \
     -o jsonpath='{.status.active[*].name}{"\n"}'
   ```
   Let a backup job finish and do not delete it. It may be holding the server's saves, and what
   it trims is the oldest of the `backup.keep` (14) archives, never the best one ([Backup
   retention](#backup-retention)). Suspending is still right: it stops the damaged world adding
   archives. A restart job already running is not stopped by the pause and can still restart the
   server. Look with `kubectl -n jdwillmsen-prd get jobs`. If a `scheduled-restart`,
   `listener-watchdog` or `hold-wedge-watchdog` job is still running, stop it now: `kubectl -n
   jdwillmsen-prd delete pod -l job-name=<that job's name> --grace-period=1`. The job does not
   start another. Do not use `delete job` for this, which can let it run on for 30 seconds.
   Never do this to a backup job.
2. Do not restart the server pod to "see if it comes back clean". The repair the
   server runs at world open drops the records it cannot find, so a clean start
   is the damage being made permanent, not the world being intact.

**Then measure it.** The point of this signal is that the size and the location
of the loss are both already known:

- The dashboard **jdwillmsen / Minecraft FWB World Integrity** has the count per
  dimension, the per-snapshot delta, the server's corruption lines and the map's
  own log line with block coordinates.
- The map's internal API has the full list rather than the logged sample. It is
  on the cluster-only port, so reach it with a port-forward. Every call to it
  in this file wants its bearer token in `INTERNAL_TOKEN`; this loads it into
  the variable without printing it, and belongs in your own terminal rather
  than an agent's. The port-forward holds the terminal it runs in, here and
  wherever else this file shows one: run it in a second terminal, and keep
  the token and the requests together in the first:
  ```bash
  INTERNAL_TOKEN=$(kubectl -n jdwillmsen-prd get secret jdwillmsen-minecraft-fwb-prd-map-internal-token -o jsonpath='{.data.token}' | base64 -d)
  kubectl -n jdwillmsen-prd port-forward deploy/jdwillmsen-minecraft-fwb-prd-map 9090:9090
  curl -s -H "Authorization: Bearer $INTERNAL_TOKEN" \
    http://127.0.0.1:9090/internal/v1/world | jq
  ```
  The response carries `chunks`, `missing` and `lost` per dimension, and up to
  20 lost chunks as block coordinates in `lostSample`. The token is the map's
  internal-token Secret. Mint nothing and print nothing else from that
  namespace in a shared terminal.
- The server's log line names how many table files went:
  `LevelDB worlds/FWB/db status NOT OK(Corruption: N missing files; e.g.: ...)`.

A missing chunk is not the same as a census that could not run. If the tables are
gone but the database's manifest still lists them, the census cannot read the
world at all: it fails, `mcmap_world_census_failures_total` moves, the gauges
hold their last values, and `JdwillmsenMinecraftWorldNotCensused` is the alert
that fires. That state resolves itself the moment the server repairs the
database, at which point the chunk count is short and the lost-chunk alert
takes over. Measured in the local test rig: 3 of 5 table files deleted left the
census failing; after LevelDB's recovery — the server's own "Trying repair" — the
next census reported 51,357 of 153,058 chunks missing.

**If only the archive size fell.** `JdwillmsenMinecraftWorldArchiveShrank`
reads bytes, so check what left before calling it loss or compaction. Suspend
the backup and the restart jobs first either way (step 1 above), and switch them on again with
the last step below once no loss is found. Look for loss first, and call it compaction only
when both checks below come out that way. The alert going quiet proves nothing:
it stops within about 3.5 days on its own. Both searches are in Grafana's
Explore, and Loki keeps 14 days.

- Signs of loss: `Corruption: N missing files` in the server's log, or a volume
  repair. The CSI driver's lines are in the `Loki` datasource (tenant
  `platform`), not `jdwillmsen Loki`:
  ```logql
  {namespace="democratic-csi", container="csi-driver"} |~ "fsck|recovering journal|errors corrected"
  ```
  Every mount logs `fsck <device> -- -f -p`, which means nothing by itself. The
  driver does not log what a clean `fsck` found; a repair fails that mount
  attempt, so read the errors around it. A mount happens when the server pod
  moves or restarts.
- To tell it from compaction, compare the save-time file lists of the two
  backups. In `jdwillmsen Loki`, take the line from the 04:00 UTC run on each
  night (the map's census prints the same kind of list all day):
  ```logql
  {namespace="jdwillmsen-prd"} |= ".ldb:"
  ```
  Each is one long line of `file:length` pairs.
  - Compaction: `.ldb` tables go and come back under new names, at about the same
    total size, and the `MANIFEST` grows. A backup caught mid-merge holds both
    generations, so it is the earlier archive that was large.
  - Loss: tables go and nothing replaces them.

**Then restore.** There are two sources to restore from, and the map's is
usually the better one:

| From | How far back | Where |
|---|---|---|
| The map's retained generation | one map refresh interval (15 min) or two | [Restoring from a retained generation](#restoring-from-a-retained-generation) below |
| The nightly backup archive | up to 24 hours | [docs/minecraft-fwb-restore-runbook.md](../../docs/minecraft-fwb-restore-runbook.md) |

The archive runbook covers choosing an archive, extracting it onto the scratch
PVC, verifying it there, and promoting it onto the live world as a deliberate
manual step. The generation procedure below replaces only its first step —
where the world on scratch comes from — and then hands back to it. Two things
specific to a chunk loss whichever source is used:

- Verify the candidate archive by its chunk count, not only by its size. The
  archive is compressed, so a few thousand chunks are a percent or two of
  bytes; the count is exact.
- Once the restore is promoted, the map's ledger still remembers the chunks the
  damaged world was missing, which is deliberate — a restart during an incident
  must not take the damage as the new normal. Clear it only after the restore is
  verified, and note that clearing it is also what lets the map start promoting
  snapshots again, so a generation you still want must be copied off first:
  ```bash
  curl -s -X POST -H "Authorization: Bearer $INTERNAL_TOKEN" \
    -H 'Content-Type: application/json' \
    -d '{"checkedAt":"<checkedAt from the GET above>"}' \
    http://127.0.0.1:9090/internal/v1/world/acknowledge
  ```
  It names the count it accepts, so a census that landed while you were reading
  the last one — and may hold losses nobody has looked at — is refused with 409
  rather than accepted in its place. Acknowledging is logged with the number of
  chunks it forgets. It is the only action that clears the alert without the
  world being repaired, so it is also the wrong move while the loss is unexplained. Without a
  verified restore, acknowledge only after the owner has said yes to the loss.

**Finally, turn the backup and the restart jobs back on**, once the world is
restored and checked, no loss was found, or the owner accepted the loss.

```bash
for j in backup scheduled-restart listener-watchdog hold-wedge-watchdog; do
  kubectl -n jdwillmsen-prd patch cronjob jdwillmsen-minecraft-fwb-prd-$j -p '{"spec":{"suspend":false}}'
done
```

A backup whose 04:00 UTC run was missed starts as soon as it is switched on, so
switch on only when the world is the one to keep.

`JdwillmsenMinecraftWorldArchiveShrank` will keep firing until the median of the
week's archives has moved past the restored size, and
`JdwillmsenMinecraftWorldChunkCountDropped` until the 24-hour baseline rolls
past it. Both are true statements about the world while they last.
`JdwillmsenMinecraftWorldArchiveChunksDropped` clears when the next archive of
the restored world is within 2% of the best one, which a good restore is.

### Backup retention

`backup.keep` (14) is no longer the whole rule. Age alone deleted the last good
archive two weeks after a loss nobody acted on: the 2026-11-16 archive
(162,882 chunks) was due to go on 2026-11-30, after a loss of 12,321 chunks on
2026-11-17. The job now records what each archive holds and decides from it.

Each night the job reads the map's census (`mcmap_world_chunks`,
`mcmap_world_chunks_lost`, through the API server, ignored if older than
`backup.retention.censusMaxAgeSeconds`) and writes `chunks=` and `lost=` into
the archive's `.meta`, with the table-file count, bytes and zero-byte count
(`ldb_files`, `ldb_bytes`, `ldb_zero`). The decision is
`scripts/backup-retention.py`, shipped in a ConfigMap and run by the existing
job image; no new image.

Beyond the newest `keep` archives, an archive is deleted only if it is none of:

- the newest archive with the highest chunk count (one archive, even if many
  tie, so a flat stretch cannot protect every night);
- the newest `quiesced=1` archive within `protectPercent` (1%) of that count.

And nothing is deleted for age at all while any of these holds, each reported
as `backup_retention_held{reason=...}` and by
`JdwillmsenMinecraftWorldArchiveRetentionHeld`:

- `world-loss-ledger`: the map's loss ledger is above zero;
- `chunk-regression`: the newest archive is more than `regressPercent` (2%)
  under the highest;
- `chunks-unknown`: the newest archive has no fresh census count.

A hold is bounded twice, because a full claim fails every backup: by
`backup.retention.hardMax` (20 archives) and by `backup.retention.budgetBytes`
(`17179869184` bytes, which is 16Gi; plain bytes only, a `16Gi` suffix fails
the render). Past either, the oldest unprotected archive beyond the newest
`keep` goes anyway. Protected archives never do.

The first nightly archive of each UTC month that passed the size floor
(`backup.minBytes`) and has a chunk count is marked `monthly=YYYYMM` in its
`.meta` and kept for `backup.retention.monthlyKeepMonths` (12). If the first
night fails those checks, the next good night of that month is taken.
The rules above pick what to delete as if nothing were kept monthly, and a
monthly copy is then taken off that list. So it never costs a nightly archive
its place, and `keep`, `hardMax` or the byte budget can be exceeded by the
monthly copies. A copy is deleted only after those 12 months. An expired copy goes in the
post-backup trim, and stays on the claim for as long as retention is held or
the copy is a protected archive. Setting it to 0 turns this off, and the next
trim then deletes the copies already kept, like any other old archive: move
them aside first if they are still wanted. The files stay
`fwb-<stamp>.tar.gz` on the backup claim; restore one the same way as a
nightly archive ([restore runbook](../../docs/minecraft-fwb-restore-runbook.md)).
`backup_monthly_newest_month` is the month of the newest copy (year*12+month);
`JdwillmsenMinecraftWorldMonthlyBackupMissing` warns from day 7, and in the
first week if last month has none. The 60Gi claim is sized for
12 monthly copies in `docs/minecraft-fwb-monthly-backup-space.md`.

**Sizing.** The claim is 60Gi (64.42 GB). A run also needs the staging copy and
the `.partial` on the same claim, each about the archive's size. At 819 MB an
archive, 20 archives plus both is 18.1 GB, 28% of the claim before the monthly
copies, and the archive is growing, hence a byte budget rather than a count alone. Incident and manual
archives kept on the claim are outside the budget; in 2026-11 about 6.5 GB of
them filled the then 20Gi claim and failed a nightly run. In practice the
budget, not `hardMax`, holds about 18 archives at that size, because the job
reserves twice the staged size before building. Before it builds the
archive the job trims to the budget less twice the staged size, and refuses to
start the `tar` if the claim has less free space than the staged world, so a
full claim of nightly archives cannot lock itself; monthly copies are never
deleted to make room, so the claim must be sized for them. `JdwillmsenMinecraftWorldBackupClaimFilling`
warns when the archives are within 5% of the budget plus the monthly copies,
or the claim reports under 10% free (an NFS claim may not report its quota,
hence both). Raise `backup.size` before raising `hardMax` or the budget.

An archive whose `.meta` is there but cannot be read is kept that night.

After an accepted world shrink, a monthly copy from before it stays on the claim
for up to a year. On a night the acknowledgement cannot be read, that copy makes
`JdwillmsenMinecraftWorldArchiveChunksDropped` fire falsely. Look for "could not
read" in the backup job's log before restoring anything.

If the acknowledgement ConfigMap cannot be read, the job deletes only what the
byte budget needs that night and nothing for age or count. If the retention step
itself fails, nothing more is deleted, the previous run's per-archive metrics are
carried forward, and `JdwillmsenMinecraftWorldArchiveRetentionFailed` fires, so
the chunk alerts keep their state.

Limits to know:

- The count is the map's census of the live world when the archive was taken,
  not a count of the archive's own LevelDB keys; the job image has no tool that
  reads them. It is the same measure the loss alerts use. It cannot see a loss
  the map has not yet counted, and a chunk Bedrock regenerates after a loss
  counts again, which is why the ledger is a separate hold.
- Only a quiesced archive is given a count. A cold copy of a world the server
  could not serve (a guard hold, a wedge) is not the world the map counted, so it
  is recorded without one and retention holds (`chunks-unknown`), instead of it
  becoming the "best" archive.
- `backup_last_artifact_chunks` is the newest archive *that has a count*, so a
  night the map could not be read does not make the chunk-drop alert resolve;
  `JdwillmsenMinecraftWorldArchiveRetentionHeld` says the night was uncounted.
- The job reads the census through the API server, which authorises the
  `<map service>:internal` name; a failure is logged as `reading the map census
  failed` with the server's error.
- The table-file figures are only proxies and decide nothing; a zero-byte table
  count above zero is the signature of the crash that cost the chunks.
- The ledger is sticky by design, so after a loss retention stays held until the
  loss is restored and acknowledged in the map. That is the intent.

**Acknowledging.** To accept a loss rather than restore it (or to give archives
taken before this change a count), create the ConfigMap the job reads; it is
not chart-managed, so a sync leaves it alone:

Only after the owner has said yes to losing these parts: this removes protection from the older,
better archives, and they can then be deleted. Copy the best one aside first.

```bash
kubectl -n jdwillmsen-prd create configmap jdwillmsen-minecraft-fwb-prd-backup-retention-ack \
  --from-literal=baseline=20261124T040000Z \
  --from-literal=chunks=$'20261116T040059Z=162882\n20261117T040105Z=150564'
```

`baseline` is the stamp of the first archive that counts: older archives stop
being the highest and lose their protection, and the chunk-drop alert clears at
the next run. `chunks` is `STAMP=COUNT` lines for archives with no recorded
count; a count the job recorded wins. A malformed `baseline` or a malformed
`chunks` line is ignored with a warning in the job log (so check the log after
creating it); an unreadable ConfigMap makes retention run without it. Neither
fails the backup. Delete the ConfigMap to withdraw it.
Removing the best archive by hand clears the alert the same way and is the one thing retention
cannot prevent; do it only after the owner has said yes to losing what it holds.

### What each signal depends on

- The chunk census needs the map (`map.enabled`) and the console bridge
  (`global.consoleBridge.enabled`), and a map image carrying the census. The
  rules evaluate against nothing until that image is deployed, which
  `JdwillmsenMinecraftWorldNotCensused` reports rather than leaving silent.
- The corruption gauge needs the console bridge sidecar, and only sees lines
  from the process it is attached to plus the history that process replays.
- The Loki rule `JdwillmsenMinecraftWorldCorruptionLogged` is evaluated
  by the platform's Loki ruler under org `jdwillmsen`. The Prometheus corruption
  rule reads the same two log lines through the bridge's gauge, so one
  corruption event raises both.

## World volume filling fast

`JdwillmsenMinecraftWorldVolumeFillingFast` fires when the server's data claim
is projected to be full within two hours at the rate of the last half hour
(`worldVolumeAlert`). The 2026-11-22 incident grew 2 GiB in 100 minutes; normal
churn (backup, map snapshots) is under 0.06 GiB per half hour. In the server
container, `du -xh /data | sort -h | tail` names what is growing. Stop the writer first; raise
the claim only if the data is wanted. Pause the restart jobs while you look, so none restarts
the server on a full disk (step 1 of [volume
read-only](../../docs/minecraft-fwb-joinability-runbook.md#volume-read-only)), and switch them
on again with its step 4 once the disk has room.

## World guard held

**Symptom.** One of these, both critical:

| Alert | Reads | Means |
|---|---|---|
| `JdwillmsenMinecraftWorldGuardHeld` | the cluster's state metrics: the `world-guard` init container has been running for 3 minutes | `GUARD_MODE: enforce`. The pod is `Init:0/2`, the server has **not** opened its database, nobody can join |
| `JdwillmsenMinecraftWorldGuardWouldHold` | the guard's log line through Loki | `GUARD_MODE: warn`. Same finding, but the server **was started**; its own repair will drop the damaged tables |

Production runs `GUARD_MODE: enforce` (since JDW-365). On a damaged world the pod stays
`Init:0/2`, the database is not opened, nothing is repaired and nothing is deleted
beyond what the crash already took; the guard re-checks every 30 s. The only ways on
are a clean check (after a restore) or an operator's accept file. A clean restart is
unaffected: `orphan-newer-than-manifest` and the other warnings in the log are
reported but never hold. **Restore, or accept the loss with the owner's yes, within 24 h** of
the page: a held server is an outage, and the next crash must be able to page again.

What the guard is, what it checks and how it fails open are in
[docs/world-guard.md](../../docs/world-guard.md). Short version: after a host loses
power, tables the database's MANIFEST names can be missing, empty or short, and the
server drops them in a repair minutes after it opens the database. The guard looks
first.

### Look

```bash
N=jdwillmsen-prd; POD=jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0
kubectl -n $N get pod $POD                       # Init:0/2 while held
kubectl -n $N logs $POD -c world-guard | tail -3 # world-guard: {"event": "held", ...}
kubectl -n $N exec $POD -c world-guard -- cat /data/.world-guard/report.json     # while held
# warn mode (or after it has exited): the guard is gone, the file is on the volume
kubectl -n $N exec $POD -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock -- cat /data/.world-guard/report.json
kubectl -n $N logs $POD -c world-guard                                           # the init container's log stays readable
```

The report names the bad tables, how many bytes of records they held, and the first
and last modification time of the lost files (the crash happened inside that window).
The 2026-11-06 crash would have read: 30 tables, `zero-byte`, 61,647,259 bytes,
modified 20:36:14 to 20:36:36.

### Held (enforce)

Do not delete the pod; the guard runs again and holds again. Suspend the backup and the restart
jobs (the first step of [World chunk loss](#world-chunk-loss)), and switch them all on again
with its last step. Then pick one:

1. **Restore a good world** (the default). The map's retained generation is minutes old:
   choose it as in [Restoring from a retained generation](#restoring-from-a-retained-generation),
   step 2, then

   ```bash
   tools/world-restore --release jdwillmsen-minecraft-fwb-prd --level FWB \
     --source generation:a --taken-at <takenAt exactly as the map printed it>   # prints the plan
   tools/world-restore --release jdwillmsen-minecraft-fwb-prd --level FWB \
     --source generation:a --taken-at <takenAt as above> --yes
   ```

   It does steps 3 to 5 of that section and the runbook's steps 2 to 4 in one go and stops
   at the first thing that looks wrong; the damaged world stays on the scratch claim as
   `FWB-damaged-<UTC>`. Afterwards do that section's step 6: the map's ledger still
   remembers the chunks the damaged world was missing, and clearing it takes the
   internal token, which the tool deliberately does not touch.
2. **Accept the loss.** Let the server open the damaged world and repair it, dropping
   the tables the guard named:

   ```bash
   kubectl -n $N exec $POD -c world-guard -- touch /data/.world-guard-accept
   ```

   Only after the owner has said yes to losing these parts; log it on JDW-341 with the
   report. The guard uses the file once and deletes it.

### Would hold (warn)

Not what production runs; read this for a release set to `warn`.

This page is best effort. The guard prints the finding every 2 s for 30 s before the
server may start, and the log shipper only reads lines written after it finds a container's
log. After a host power loss the shipper on that node may itself start more than 30 s after
the guard, and the line is then never shipped. Do not read a quiet `WouldHold` as a clean
world on a day the node rebooted: look at the guard's own log (`kubectl logs $POD -c
world-guard`) and `report.json`. The server's own corruption alerts and the chunk census
still fire as before. The enforce page does not have this gap (it reads state metrics).

The server is already running on the damaged database. Treat it as [World chunk
loss](#world-chunk-loss) from the top, using the guard's report for the size of it:
suspend the backup and the restart jobs (step 1 there), do not restart the server (its repair is
the loss), restore from a generation, and switch them on again with its last step.

### Rolling the guard back, and turning it on

- Blocking wrongly: accept it (above, with the owner's yes), then set `GUARD_MODE: warn` in
  `values-map-pack.yaml` (one line, announced like any change to this pod). Setting `enforce`
  again after that needs the owner's sign-off.
- Removing the init container (and the `world-sync` sidecar, if it has been turned on with
  `global.worldSync.enabled` in `values-prd.yaml`; it ships off) is chart-only and touches no data. The guard writes only
  `/data/.world-guard/report.json` and consumes `/data/.world-guard-accept`; it never
  writes under `worlds/`.
- The script in `values-map-pack.yaml` is generated: edit
  `tools/world-guard/world_guard.py`, run `tools/world-guard/embed.py --write`.
- Production is `enforce`; `warn` is the soak setting for a new release. Putting `warn`
  back needs the owner's sign-off.

## Restoring from a retained generation

The map holds the last two world snapshots it proved whole, on its own PVC
under `/data/generations`, and stops promoting new ones the moment the chunk
census reports a loss. So after a loss the newest copy it holds is from
*before* the loss — minutes of play rather than the archive's hours. The map
image must be one that carries generations (`map.image.tag`); if
`mcmap_generations` is absent or `0`, there is nothing here to restore from
and the archive runbook is the only path.

This replaces **Step 1** of
[the restore runbook](../../docs/minecraft-fwb-restore-runbook.md#step-1--run-the-restore-job):
it puts a world on the scratch claim without running the restore Job. Its
[Conventions](../../docs/minecraft-fwb-restore-runbook.md#conventions),
[Before you start](../../docs/minecraft-fwb-restore-runbook.md#before-you-start)
and Steps 2 to 4 are unchanged and are what verifies and promotes the result.
Read that file first; everything it says about not booting the world you are
about to promote, and about saving the damaged world aside, applies here too.

**Provenance**, in the same sense as the runbook's own
[Provenance of the commands](../../docs/minecraft-fwb-restore-runbook.md#provenance-of-the-commands):
the map has kept generations in production since 2026-10-05, when its first
snapshot was counted whole and promoted and `mcmap_generations` read 1. The
copy below has not been run against production, since that takes the server
and the map down. The copy pod's shell logic and the layout it
reads were exercised against a real world in the local test rig; the claim
names, the map Deployment's name and both security contexts were checked
against `helm template` with the production value files; the read-only mount
of the map PVC in a second pod on its node was exercised read-only against
production. Everything from step 5 on is the runbook's, with its own
provenance.

### 1. Record what production runs, before anything scales down

Do [Record what production runs
now](../../docs/minecraft-fwb-restore-runbook.md#record-what-production-runs-now)
first. The server's version only appears in the log of the running pod, and
Step 2 needs it.

### 2. Choose the generation

```bash
kubectl -n $N port-forward deploy/$R-map 9090:9090
curl -s -H "Authorization: Bearer $INTERNAL_TOKEN" \
  http://127.0.0.1:9090/internal/v1/world | jq .generations
```

```json
{
  "current":  {"name": "a", "takenAt": "2026-10-01T23:43:38Z", "files": 412, "bytes": 780906719},
  "previous": {"name": "b", "takenAt": "2026-10-01T23:28:37Z", "files": 412, "bytes": 780888301},
  "damaged":  {"name": "damaged", "takenAt": "2026-10-02T02:04:49Z", "files": 405, "bytes": 736112044}
}
```

`current` is the newest snapshot the census found whole and is normally the
one to take. Take `previous` instead when `current`'s `takenAt` is **after**
the first corruption line from the server — the census counts whole chunks
only, so a world that lost part of a chunk's records can still be promoted,
and the dashboard's corruption panel is where that timestamp is. `damaged` is
kept for [measuring the
loss](../../docs/minecraft-fwb-restore-runbook.md#measuring-the-loss) and is
never a restore source.

Compare the chosen `takenAt` with the newest good archive's timestamp. That
difference is what this saves; everything else about the decision is the
runbook's [Decide that a restore is the right
move](../../docs/minecraft-fwb-restore-runbook.md#decide-that-a-restore-is-the-right-move).

### 3. Scale the server and the map down

```bash
kubectl -n $N scale statefulset $R-minecraft-bedrock --replicas=0
kubectl -n $N wait --for=delete pod/$R-minecraft-bedrock-0 --timeout=180s
kubectl -n $N scale deployment $R-map --replicas=0
kubectl -n $N wait --for=delete pod -l app=$R-map --timeout=180s
```

The map is scaled down because its PVC is RWO and the copy pod needs it, not
because the generations are at risk: the map promotes nothing while chunks are
lost. `JdwillmsenMinecraftMapStale` fires while it is down, as does
`JdwillmsenMinecraftWorldNotCensused` after a while. Both are true.

The server is down from here until the runbook's Step 4 scales it back up.

### 4. Copy the generation onto the scratch claim

The map's PVC is mounted **read-only**, so this cannot damage the copy it is
reading even if the pod is wrong. Set `GEN` to the `name` chosen above and
`TAKEN` to its `takenAt`, exactly as the API printed it.

A name is a slot, not a snapshot: the map writes each new snapshot into the
slot `current` does not name, so between choosing and Step 3 stopping the map
a capture can put a different snapshot under the name you picked. The pod
therefore refuses to copy unless the slot still holds the snapshot taken at
`TAKEN`.

```bash
GEN=a
TAKEN=2026-10-01T23:43:38Z
kubectl -n $N delete pod restore-generation --ignore-not-found --wait=true
sed "s|__GEN__|$GEN|g; s|__TAKEN__|$TAKEN|g" <<'EOF' | kubectl create -f -
apiVersion: v1
kind: Pod
metadata:
  name: restore-generation
  namespace: jdwillmsen-prd
  labels: {purpose: restore-generation}
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 2000
    fsGroup: 2000
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: copy
      image: alpine/k8s:1.37.0
      command: ["sh", "-c"]
      args:
        - |
          set -eu
          GEN=__GEN__
          SRC=/mapdata/generations/$GEN
          [ -f "$SRC/generation.json" ] || { echo "FATAL: $SRC is not a complete generation"; exit 1; }
          grep -qF '"takenAt":"__TAKEN__"' "$SRC/generation.json" || { echo "FATAL: slot $GEN no longer holds the snapshot taken at __TAKEN__; choose again from the markers below. Nothing copied."; cat /mapdata/generations/*/generation.json; exit 1; }
          cat "$SRC/generation.json"; echo
          [ ! -e /scratch/FWB ] || { echo 'FATAL: /scratch/FWB already exists; clear it or save it aside first. Nothing copied.'; exit 1; }
          cp -a "$SRC/FWB" /scratch/FWB
          sync
          echo "copied $(find /scratch/FWB -type f | wc -l) files, $(du -sb /scratch/FWB | cut -f1) bytes from generation $GEN"
          echo "db files: $(ls /scratch/FWB/db | wc -l)"
          ls -la /scratch /scratch/FWB
          df -h /mapdata /scratch | tail -2
      resources:
        limits: {cpu: "1", memory: 512Mi}
        requests: {cpu: 200m, memory: 128Mi}
      securityContext:
        allowPrivilegeEscalation: false
        capabilities: {drop: ["ALL"]}
      volumeMounts:
        - {name: mapdata, mountPath: /mapdata, readOnly: true}
        - {name: scratch, mountPath: /scratch}
  volumes:
    - name: mapdata
      persistentVolumeClaim: {claimName: jdwillmsen-minecraft-fwb-prd-map, readOnly: true}
    - name: scratch
      persistentVolumeClaim: {claimName: jdwillmsen-minecraft-fwb-prd-restore-scratch}
EOF
n=0; until kubectl -n $N get pod restore-generation -o jsonpath='{.status.phase}' | grep -qE "Succeeded|Failed" || [ $n -ge 150 ]; do n=$((n+1)); sleep 3; done
kubectl -n $N get pod restore-generation -o jsonpath='{.status.phase}{"\n"}'
kubectl -n $N logs restore-generation
```

Proceed only on `Succeeded`. Check that the file count the pod reports matches
the generation's `files`, and that the `db files` count is that minus the
three files beside the database (`level.dat`, `level.dat_old`,
`levelname.txt`). If `/scratch/FWB` already held a world, deal with it exactly
as the runbook's [What is parked on the scratch
claim](../../docs/minecraft-fwb-restore-runbook.md#what-is-parked-on-the-scratch-claim)
says and re-run; the pod refuses rather than overwriting, and the generation
is untouched either way.

```bash
kubectl -n $N delete pod restore-generation --wait=true
```

### 5. Verify and promote with the runbook

Continue at the runbook's [Step 2 — verify on a copy, never on the scratch
world
itself](../../docs/minecraft-fwb-restore-runbook.md#step-2--verify-on-a-copy-never-on-the-scratch-world-itself).
From here nothing is specific to generations: the world on scratch is verified
by booting a copy of it on the exact server production runs, the damaged live
world is saved aside, and the promotion is compared by sha256 manifest. One
expectation differs — the verify pod's `db files` count is compared against
the copy pod's output above rather than against a restore Job's.

### 6. Bring the map back, then acknowledge

After the runbook's Step 4 has the server `Ready`:

```bash
kubectl -n $N scale deployment $R-map --replicas=1
```

Only then clear the map's ledger, with the `POST .../acknowledge` call under
[World chunk loss](#world-chunk-loss) above. Read `checkedAt` afresh for it:
the map counts the world again as it starts, so the value from before the
restore has been replaced and the call answers `409` with it. On a `409`,
read `/internal/v1/world` again and retry with the value it gives. Acknowledging is also what lets
the map promote snapshots again, so doing it earlier would let the next
snapshot overwrite the generation you are restoring from. The map's first
cycle after that promotes the restored world, and `mcmap_generations` returns
to `2` one cycle later.

### What the map does on its own

- It promotes a snapshot to `current` only when the census proved it whole.
  A snapshot that lost chunks goes to `generations/damaged` instead and
  displaces neither generation; only the first such snapshot is kept.
- A capture interrupted part-way — including by the node dying, which is the
  case this exists for — leaves the generation that was current whole and
  named. A copy is a generation only once its `generation.json` marker is
  there, and the next start discards anything a killed capture left.
- A volume with no room left costs the copy being built and nothing else; the
  retained copies are never deleted to make space. The failure shows up as
  `mcmap_generation_captures_total{outcome="failed"}` and the restore point
  simply ages.
- Generations are hard links to the mirror's files, so two of them cost one
  world plus what changed between them, not three worlds. Measured on the
  prd volume (2026-10-05): 909 MiB used of 4.84 GiB usable — 745 MiB world
  mirror, 80 MiB tiles, 84 MiB renderer — and 18% of the claim. The ceiling
  is a damaged snapshot and two frozen generations each pinning tables the
  mirror has since compacted away, about three worlds plus the tiles and the
  renderer, around 2.4 GiB or 49%. `JdwillmsenMinecraftVolumeNearFull` fires
  at 80% of any claim in the namespace, which is the signal to expand the map
  PVC; TrueNAS iSCSI expands online.

## Going back to the earlier renderer

The map downloads its renderer by sha256 into `tools/unmined/<sha256>/` on its
volume and keeps every build it has installed. For a volume that has lost the
earlier build, `map.rendererCopy` renders two Jobs that read it from the store
named in the values. Both come from a suspended CronJob and run only when
started by hand. Neither one logs the key.

The key can read that one object and nothing else. It is made with the owner's
approval and kept in Vault; only `access_key` and `secret_key` are read.

`map.rendererCopy.enabled` is off until the key is stored, because an
ExternalSecret with nothing to read would mark the whole app Degraded. Turn it
on in its own change, then run the check.

If the archive moves to another S3 server, change `endpoint`, `region`,
`bucket`, `object` and `caCert` under `map.rendererCopy` (`archiveSha256` too
if it is packed again), and give the new server a key that can only read that
object. The Jobs use plain S3 calls and need no other change. Making the key is
specific to the kind of server. `secretStore` names the store the key is read
from.

```bash
ns=jdwillmsen-prd
map=jdwillmsen-minecraft-fwb-prd-map
# Fetches, verifies and unpacks. Mounts no map volume.
kubectl -n $ns create job --from=cronjob/$map-renderer-check renderer-check
kubectl -n $ns wait --for=condition=complete job/renderer-check --timeout=15m
kubectl -n $ns logs job/renderer-check

# Puts the build back on the map volume. Runs beside the map pod, on its node,
# so the map has to be scaled up.
kubectl -n $ns create job --from=cronjob/$map-renderer-restore renderer-restore
kubectl -n $ns wait --for=condition=complete job/renderer-restore --timeout=15m
kubectl -n $ns logs job/renderer-restore
```

Going back to an earlier map release needs the restore only when
`tools/unmined/` no longer holds that release's build; the map keeps every build
it installed, so usually reverting the tag is enough. When the build is missing,
run the restore first, while the newer map is still up, then revert. A map
already reverted without it keeps serving its existing tiles but takes no new
snapshot, and picks the build up on its next cycle once restored, with no
restart. Tiles are kept either way: changed areas are redrawn by the older
build, and the rest stay as they were.

The restore writes nothing when the installed build already matches. A build
that differs is renamed to `<sha256>.failed-<time>` and kept. It mounts only
`tools/unmined/`. If a run is interrupted, delete the Job and run it again: the
build may be missing until then, and the next run removes the staging directory
left behind once it is older than a run may last.

## Live layer

The map draws players and mobs where they are now, a second or two behind
the game.

```
script pack in the world   prints one line per list, once a second, to the server console
console bridge (sidecar)   keeps the newest 256 of those lines      GET /script, long poll
map                        newest whole list per dimension, in memory
browser                    GET /api/live, server-sent events, behind the map's login
```

- **The pack** is a behaviour pack on the stable script API. It reads
  positions and prints them, and does nothing else: no commands, no
  experiments, no resource pack, so the world stays a no-cheats world with
  its achievements. It ships inside the map image and is put into the world
  by the `install-map-pack` init container on the game server pod
  (`minecraft-bedrock.initContainers` in `values-map-pack.yaml`), which runs
  `install-pack` before the server opens the world.
- **The bridge** (0.7.0 and later) recognises the pack's lines by their
  `[Scripting] MCMAP1` prefix and holds them apart from the join and leave
  events the agent reads.
- **The map** (1.4.0 and later; the pack itself needs 1.5.0) asks the bridge
  for them, drops positions older than `map.live.ttl`, and streams the rest.
  Its settings are `map.live` in `values.yaml`.

The pack prints a heartbeat with every sample even when nobody is online, so
a layer that has gone quiet is broken, never merely empty.

### The init step cannot hold the server, and must stay that way

An init container that fails keeps the game server from starting. This one
is built not to: a missing world, an unwritable volume, a pack list it cannot
parse — the installer logs it and exits 0, and the server starts without the
pack. `tools/tests/test-map.sh` pins the pod spec around it so that stays
true — no Secret, one mount, the map's own image at a tag no newer than the
map's, the server's own user, no wrapper and no probe. The step is in a file of its own,
`values-map-pack.yaml`, which Renovate is told to leave alone: the map's image is merged
unattended, and that update must not reach the game server's pod. The comment on `minecraft-bedrock.initContainers`
has the reasons.

Two things can still hold the server in `Init`:

- **A replacement the installer could neither finish nor undo.** Updating an
  installed pack moves the old one aside first; if the new one cannot be put
  in place and the old one cannot be put back, the installer exits non-zero
  on purpose and the kubelet runs it again. The second run finds nothing to
  move aside, so it installs or skips like any other and the server starts.
  It is one retry, not a loop, and the container's log says `holding the
  server` when it happens.
- **The image pull.** The node keeps the image once it has it, but a server
  restart that has to fetch a new tag while ghcr.io is unreachable waits in
  `Init:ImagePullBackOff` until it can. That is true of every image in the
  pod, and this adds one.

### Turning it off

**Removing the init container does not remove the pack.** The pack's files
and the world's registration of them are on the server's volume
(`behavior_packs/mcmap-live/` and `worlds/FWB/world_behavior_packs.json`).
Delete the block and the server restarts with the pack still loaded.

To take the pack out of the world:

1. In `values-map-pack.yaml`, change the init container's argument from `install-pack`
   to `uninstall-pack`. Leave the rest of the block exactly as it is.
2. In the same change set `map.live.enabled: false`, so the map stops asking
   for records and the two live alerts are not rendered. Without this
   `JdwillmsenMinecraftMapLiveStale` fires fifteen minutes later, correctly.
3. Merge. The sync announces the restart to connected players and restarts
   the server; the init container unregisters the pack and deletes its files
   before the server starts.
4. Confirm it, because the uninstaller fails open exactly as the installer
   does and a step that could not run leaves the pack in place:

   ```bash
   kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c install-map-pack
   # expect: "pack uninstalled"
   kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock | grep -E 'Pack Stack|MCMAP1' | head
   # expect: "Pack Stack - None" and no MCMAP1 lines
   ```

Leave `uninstall-pack` in place afterwards. It does nothing on a world with
no pack, and removing the block is another server restart that buys nothing;
fold it into the next change that restarts the server anyway.

`map.live.enabled: false` on its own is the smaller switch. It restarts only
the map and takes the markers off the page, and it does **not** unload the
pack: the server goes on sampling and printing. Use it for a problem in the
map or the browser, never for one in the server.

**When to roll back.** When the 30-minute average of `mc_agent_server_tps`
sits more than 2.0 below the average for the same half hour of the day over
the previous seven days:

```promql
max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m]))
  -
(
    max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m] offset 1d))
  + max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m] offset 2d))
  + max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m] offset 3d))
  + max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m] offset 4d))
  + max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m] offset 5d))
  + max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m] offset 6d))
  + max(avg_over_time(mc_agent_server_tps{namespace="jdwillmsen-prd"}[30m] offset 7d))
) / 7
```

Below `-2` is a rollback, by the procedure above, not something to tune in
place. Lowering `PACK_MOB_CAP` is not a substitute: the cap bounds what the
pack reads and prints, but the server still walks every entity to find the
nearest thousand. Read `mcmap_live_pack_scan_seconds` and
`mcmap_live_pack_interval_seconds` beside it; an interval above one second is
the pack slowing itself down because its samples were taking too long. The
same hours are compared because TPS follows who is online, and because a
restart lifts it by itself (see `scheduledRestart`), which the rollout's own
restart will do on its first day.

### When the layer is stale

`JdwillmsenMinecraftMapLiveStale` (no record for `map.live.alert.staleAfter`)
or `JdwillmsenMinecraftMapLiveNeverStarted` (no record at all in
`map.live.alert.lookback`), both warnings. Nothing but the markers is
affected. Work down the path, and stop at the first hop that has nothing:

1. `mcmap_live_frames_total` by `result`, and `mcmap_live_polls_total` by
   `result`, on the map. Polls `failed` or `busy` with no frames: the map
   cannot reach the bridge. Polls `empty` only: the bridge has nothing to
   give. Frames `unparseable`: the pack and the map disagree about the
   format, which the shared image tag exists to prevent.
2. `mc_console_bridge_script_records_total` by `result` on the bridge, with
   `mc_console_bridge_console_connected`. Not counting while connected: the
   server is not printing records.
3. The server log for `[Scripting]`. `Pack Stack - None` at start means the
   pack is not installed, and the `install-map-pack` container's log says why
   it skipped. A pack stack line naming `mcmap live positions` with no
   `MCMAP1` lines after it means the script failed to load, and the
   `[Scripting]` error beside it says how.

A server restart is not an outage of this layer and does not alert: the pack
stops with the server and resumes when the world has loaded, minutes later.

### Known limits

- **Log volume.** The pack writes about 11 to 14 KB/s of records to the
  server's stdout, roughly 1 GB a day, at the load measured on a copy of this
  world. Every byte is a container log line, and the whole cluster was
  sending Loki about 16 KB/s before it, so this about doubles the cluster's
  log ingest. Nothing in the collector drops these lines. A drop rule for
  `[Scripting] MCMAP1` belongs in the platform repo and is not part of this
  chart.
- **Console history.** The server keeps the last 50 console lines and
  replays them to the bridge whenever it reconnects. The pack fills those 50
  lines in a few seconds, so what a reconnect replays is now almost all
  records. Anything the bridge used to recover from that history has to have
  been printed in the last few seconds: joins and leaves, and the
  world-open corruption line `JdwillmsenMinecraftWorldCorruptionReported`
  reads. A bridge that is connected when a line is printed still sees it.
- **Restarts.** The pack is loaded when the server starts and at no other
  time. Installing it, removing it, a new map image tag in the init
  container and a changed `PACK_MOB_CAP` all take effect on the next server
  restart, which changing that block causes. For that reason the init
  container's tag does not follow `map.image.tag`: a map release that leaves
  the pack alone moves only the map's tag and restarts only the map. Move
  the init container's tag when the pack or its installer changed, and never
  past the map's.
- **A brand-new volume.** The installer skips a world that does not exist
  yet, and the server only creates it on its first start. So a server
  started on an empty volume runs without the pack until it is restarted
  once, and `JdwillmsenMinecraftMapLiveNeverStarted` fires meanwhile. A world
  restored onto the volume is there before the pod starts and is not
  affected.

## Deploy announcements

ArgoCD auto-syncs with selfHeal, so merging is deploying. A PreSync hook
(`templates/deploy-announce-hook.yaml`) tells players in game before a sync
disturbs them. It compares digests of the workloads' values, recorded by the
previous sync in the `-server-spec-hash` ConfigMap, with the digests of the
sync it is part of:

| What changes | In game | Held |
|---|---|---|
| Game server pod | Countdown of `deployAnnounce.leadSeconds`, only if someone is online | Yes, for the countdown |
| Chat agent pod | One line, server not restarting | No |
| Web map pod | One line: the map is restarting, back in about two minutes, the game is not affected | No |
| Map and server together | The server countdown only; the map line is not sent separately | As for the server |
| Anything else | Nothing | No |

Renovate merges map image bumps unattended, several times a week, so those
restarts are now announced like any other. The map digest covers everything
the map's pod template reads (image, env, resources, and the few values
outside `map.*` that reach its env) and leaves out `map.host`,
`map.persistence` and the alert thresholds, which never restart the pod.

The map line is skipped, with a log line saying why, when the server reports
nobody online or only the actors in `global.actors` (the agent and the AFK
bots). If the player list cannot be read the line is sent anyway.

The first sync after this was introduced finds no map digest in the ConfigMap.
That is treated as unknown: nothing is announced and the digest is recorded,
so the next map change is announced. The hook never fails a sync; every error
path logs and exits 0.

| Value | Default | Effect |
|---|---|---|
| `deployAnnounce.map.enabled` | `true` | Announce map restarts. Needs `map.enabled` and `deployAnnounce.enabled`. |
| `deployAnnounce.map.message` | see `values.yaml` | The line sent, with section-sign colour codes. |

Tested by `tools/tests/test-deploy-announce.sh`, which runs the script as
rendered against a stubbed `kubectl`.

## Map admin access

The map's admins are the game's own operators, read through the console bridge
from the game's permissions file, which is not in git. Three values switch it:

| Value | Default | Effect |
|---|---|---|
| `map.admin.enabled` | `true` | An operator who is logged in is an admin: the page shows them the server's status and, with passkeys on, lets them add a passkey. Sets `ADMIN_ENABLED`, and `PUBLIC_ORIGIN` to `https://` plus `map.host`. |
| `map.admin.passkeys` | `false` | Passkey login, so an admin can log in without the game. Sets `PASSKEYS_ENABLED`. A passkey is bound to the origin above. |
| `map.admin.loki.enabled` | `true` | Ship the Loki copy of the passkey-added alert (see below). |

Turn them on in order: admin first, then wait until `mcmap_admin_operators`
reads at least 1 in production, then passkeys in a change of their own. Passkeys
on with admin off does not render, because the map refuses to start that way.

To turn it off, switch passkeys off alone, or both off in one change (never
admin alone). Argo syncs it and the map restarts; announce the restart as
described under "Deploy announcements".

Two alerts reach the owner directly, because they carry `tenant: jdwillmsen`:

- `JdwillmsenMinecraftMapPasskeyAdded` fires when a passkey is confirmed. It is
  two rules of one name: the confirmation counter, which sees every
  confirmation including one made after revoking all the others, and the
  persisted passkey gauge, which catches one confirmed before a new pod's first
  scrape. When both see the same passkey the owner gets two alerts of that name.
- `JdwillmsenMinecraftMapPasskeyLoginRefused` fires when a login whose signature
  was good is still refused (a counter that went back, a replay, a holder who
  is no longer an operator, a passkey never confirmed). Refusals before the
  signature is checked are anyone's to make and do not page.

The Loki copy of the passkey-added alert is evaluated by the platform's Loki
ruler (see `world-integrity-loki-rule.yaml`) and fires under its own name,
`JdwillmsenMinecraftMapPasskeyAddedLogged`, alongside the PrometheusRule's.

`tools/tests/test-map.sh` pins the switches, their order and the origin.
`tools/tests/test-map-admin.sh` pins the alerts, with promtool cases for a
restart gap and for revoking every passkey and then adding one, and the Loki
rule.

## Browser checks

`map.checks` runs the map's own browser checks against this map on a
schedule: a real browser, loading the page from the public hostname, with a
session that belongs to no player and can only read. It is **off**, nothing
in production's values turns it on, and **as this cluster stands it cannot
be turned on**: see "What has to be true first".

It exists because the map can only be entered by a player typing a code in
the game, so nothing automated had ever seen the page with a session. Faults
that only show with real players on it were found by the players. What the
checks are, and the design of the session, is in the map's README in
`gameops` (`minecraft/mcmap/README.md`, "Service sessions" and "Browser
checks").

### What it adds

| Resource | What it is for |
|---|---|
| `Password` and `ExternalSecret` `<release>-map-checks-secret-g<n>` | The secret the checks exchange for a session, generated in the cluster and never seen by anyone |
| `SERVICE_SESSION_SECRET` and an annotation on the map | Switches the map's exchange on, on its internal port only, and restarts the map onto each new Secret |
| `CronJob` `<release>-map-checks` | One run: an exchange on the internal port, then about two and a half minutes of browser against `map.host` |
| `NetworkPolicy` `<release>-map-checks` | Limits the job's pod to the name server, the map's internal port and the gateway |
| `PrometheusRule` `<release>-map-checks` | The alerts below |
| With `evidence.enabled`: a `PersistentVolumeClaim`, a `Deployment` and a `NetworkPolicy` `<release>-map-checks-evidence` | Screenshots of failed checks, a pod to read them through, and nothing in or out of that pod |

The route is not touched. The exchange is on the map's internal port, which
the route has never published, and `tools/tests/test-map.sh` fails if
turning the checks on changes that.

### What has to be true first

**The platform does not enforce network policy in this namespace, and the
checks must not run until it does.** The tenant definition in the platform
repository (`tenants/jdwillmsen/tenant.yaml`) gives `jdwillmsen-prd` the
default policy tier without `enforce: true`, and a namespace that is not
enforced is rendered allow-all policies for ingress and egress. Policies
only ever add, so the checks' own `NetworkPolicy` would be applied here and
restrict nothing.

That matters for this workload more than any other in the chart. The job is
a browser, and Chromium in a container runs without its own sandbox, because
the sandbox is made of user namespaces an unprivileged container may not
create. What stands in for it is the pod around it, and the part of that
which keeps a misbehaving browser from the game server's console bridge,
the agent and every other Service in the cluster is the network policy.

So the chart refuses to render the checks enabled unless
`map.checks.networkPolicyEnforced` is `true`, and that value is to be set
only once it is. What has to change is in the platform repository, is the
owner's to decide, and is not small:

- `enforce: true` on the `jdwillmsen-prd` namespace in
  `tenants/jdwillmsen/tenant.yaml`. That makes the whole namespace
  default-deny, not only the checks.
- Before that, every flow the namespace's workloads rely on has to be
  allowed by name, because today nothing has ever had to be. At least:
  players reaching the game server from outside; the game server and the
  agent reaching Xbox Live and whatever else they authenticate against (the
  tenant file itself records that its 443-only external egress is
  unverified for this); the agent's and the bots' other outbound calls; the
  gateway reaching the map's public port; Prometheus scraping every
  metrics port; the map reaching the console bridge and the agent, and the
  agent reaching the map's internal port; and the jobs that speak to the
  cluster's API.
- A way to see it took: a pod in the namespace that can no longer reach
  something it was never meant to.

Until then the secret can be generated (step one below) and nothing else.

### Turning it on

Three things from elsewhere, then two changes here.

- A map image that has service sessions, and the first
  `minecraft-map-checks` image, both released from `gameops`.
- The platform enforcing network policy in this namespace, as above.
- The owner's approval to run the scheduled checks against the live map.
  Merging step two is that approval; nobody else gives it.

1. **Generate the Secret.** Set `map.checks.secret.create: true` and
   nothing else. This renders the generator and its `ExternalSecret` only;
   the map does not read the Secret, is not restarted, and serves no
   exchange. Merge, let ArgoCD sync, and confirm the `ExternalSecret` is
   `SecretSynced`:

   ```bash
   kubectl get externalsecret -n jdwillmsen-prd minecraft-fwb-map-checks-secret-g1
   ```

   The order is not a nicety. A workload wired to a secret in the commit
   that first asks for it is how this chart got its 40-hour outage
   (`docs/incidents/2026-09-06-fwb-console-bridge-secret.md`). The chart
   refuses to render step two without step one.

2. **Switch the checks on.** Set `map.checks.enabled: true`,
   `map.checks.networkPolicyEnforced: true`, and `map.checks.image.tag` and
   `map.checks.image.digest` to the released image's; the chart refuses a
   tag without a digest. Set `map.image.tag` to a map that has service
   sessions if it is not there already. This restarts the map, which is a
   few seconds of the page being away and costs the game nothing.

One thing about this cluster still wants an answer, because nothing in this
repository can give it: whether the public hostname resolves, from a pod, to
something the policy lets through. The policy allows the gateway's
namespace. A network plugin that judges the address the browser dialled,
and not the gateway pod behind it, needs that address in
`map.checks.networkPolicy.publicCIDRs`. The first run says: with the policy
in the way, `login-screen` and `map-loads` fail and nothing after them
runs.

The first scheduled run is at twenty past the next hour that is not one of
the hours left out. To see one sooner, wait: creating a Job by hand is a
change to the cluster made outside git.

### The Secret, the map, and the order they arrive in

The map reads the secret once, when it starts, and the reference is
optional so that the map can never be left waiting on a Secret, which is
the outage this chart has had. The cost of that choice is a failure mode:
**a map that starts before its Secret exists runs with the exchange off,
and stays that way until it is restarted.** The exchange answers 404, the
`exchange` check fails on every run, and
`JdwillmsenMinecraftMapChecksFailing` fires.

Two things keep that from happening, and one gets out of it:

- The Secret's generator and `ExternalSecret` are a sync wave ahead of
  everything else, so ArgoCD has seen the Secret exist before it changes
  the map.
- The map's pods carry the Secret's name as an annotation, so a new Secret
  is a change to the map's pod template and the map is restarted onto it,
  after the wave above.
- If it happens anyway, raise `map.checks.secret.generation`. A new Secret
  is made and the map restarted onto it, in that order.

### Rotating the secret, and taking the session back

Raise `map.checks.secret.generation` by one, in git. The number is part of
the Secret's name, so:

- a Secret of the new name is generated;
- the map is restarted onto it, and the job presents it from its next run;
- the old `ExternalSecret` is pruned by ArgoCD, and the Secret it owned
  goes with it;
- sessions are signed with a key derived from the secret, so every session
  issued under the old one stops working as the map comes back.

`tools/tests/test-map.sh` renders both generations and fails if the change
touches anything but the generated Secret, the map and the job. Nothing is
deleted or restarted by hand, and no alert here tells anyone to.

To switch the checks off, set `map.checks.enabled: false`. The job, its
policy and its alerts go, and the map restarts without the secret, which
switches the exchange off and ends any session still alive. Leave
`secret.create` on if the checks are coming back; turn it off too to remove
the Secret.

### What it may see and do

The session reads what every logged-in player is shown alike and nothing
that is one player's own: no waypoints, no standing with a village, no
"me". It is no player by how the map is made, holds no role and can be
given none. It can send nothing but a `GET`. It lasts
`map.checks.sessionTTL`, ten minutes, and cannot be renewed. The runner
itself aborts every request that is not a read before it leaves the
browser, and never touches the game.

### When it runs, and as what

`map.checks.schedule`, hourly at twenty past, UTC, leaving out 03:00 to
06:59 (the backup, the census and the map's quiet windows) and 16:00 to
16:59 (the daily restart). `tools/tests/test-map.sh` reads those jobs'
schedules and deadlines out of the rendered chart and fails if a run could
overlap one.

The pod is a browser on the nodes the game server runs on, so it is held
to one CPU and 1 GiB, which a run fits in with room; it requests a quarter
of a CPU and 512 MiB; and the scheduler is asked to put it on a node the
server is not on, where there is one. It runs as the image's own
unprivileged user, uid 1001, on a read-only root filesystem, with no
capabilities, no privilege escalation, the default seccomp profile and no
service account token: it asks nothing of the cluster's API. Its image is
pinned by digest.

### Results

A run's verdict is its Job's. The runner exits 0 when every check passed or
had nothing to look at, 1 when a check failed and 2 when the run broke or
was stopped, so a failed Job is a failed run, and that is true whatever
became of the pod: one killed for memory or at its deadline wrote nothing
and is a failed Job all the same. The alerts read the Job's and the
CronJob's own state from kube-state-metrics. There is no exporter and
nothing to scrape.

What each check found is in the Job's log: one line of JSON a check, with
its name, `pass`, `fail` or `skip`, a reason, how long it took and what it
measured. A check that needs a player online or a mob loaded skips on a
quiet world, and a skip is not a failure. The log has no field that holds
words off the page: a name, a reason and a measure are each one of a
closed list in the suite, so it holds no coordinate, gamertag or name, and
is safe to paste. How far each mob's face sits from the middle of its plate
on the real page is there too, as `gauge` lines.

### Evidence

Off. A failure is then its log line, and that is how this is meant to run.

`map.checks.evidence.enabled: true` keeps a screenshot of the page for each
failed check, on a volume, and the chart will not render it without
`map.checks.evidence.acknowledgePrivateData: true` beside it. That second
value is whoever turns evidence on saying they have read this.

**What lands on disk.** Pictures of the live map as a logged-in player
sees it: where every online player is at that moment, by gamertag, with
their heads; trails of where they have been; named mobs and their name
tags; beds, containers and structures at their real coordinates; and
whatever card or sheet was open, with exact x, y and z. With
`map.checks.evidence.pages: true`, also the page's HTML, which holds the
same as text, and the text of what went wrong. Never a browser trace, a
request or a response, and never the session cookie.

**Who can read it.** Anyone who can exec into, or copy from, pods in this
namespace, since the reader pod has the volume mounted; anyone who can
create a pod in the namespace that mounts the claim; and anyone with
access to the storage behind the `storageClass`, which is not encrypted by
anything here. Nobody through the network: the reader has a policy of its
own that allows nothing in and nothing out, to the extent the namespace
enforces policy at all.

With it on:

- It stays on the volume. The newest `keepRuns` failed runs are kept, five,
  and none older than `keepDays`, seven; a run's evidence is capped at
  `maxMegabytesPerRun`; a volume that is full costs the evidence and never
  the run's verdict.
- The volume is `ReadWriteOnce`. The job writes it; a pod that does
  nothing, `<release>-map-checks-evidence`, holds it read-only so that
  there is something to copy it out of, and the job is made to run on that
  pod's node.
- It is fetched by whoever is looking into the failure, to their own
  machine:

  ```bash
  kubectl cp -n jdwillmsen-prd \
    "$(kubectl get pod -n jdwillmsen-prd -l app=minecraft-fwb-map-checks-evidence -o name | cut -d/ -f2)":/var/lib/mcmap-e2e/evidence ./evidence
  ```

- It is never committed, attached to a pull request, an issue or a ticket,
  or pasted into a chat. What goes in those is the log line.
- Delete the copy when the failure is understood, and turn evidence off
  again: switching it off removes the volume and what is on it.

### Alerts

| Alert | Fires when |
|---|---|
| `JdwillmsenMinecraftMapChecksFailing` | The last run's Job failed: a check failed, the run broke, the pod was killed, or it never finished by its deadline. Until a run passes |
| `JdwillmsenMinecraftMapChecksStale` | No run has been started for `alert.staleAfter`, seven hours, and still none `alert.staleFor` later. Seven covers the five the schedule leaves each night and a run skipped beside it |
| `JdwillmsenMinecraftMapChecksNeverRan` | Switched on, and the CronJob has never started a run |
| `JdwillmsenMinecraftMapServiceExchangeRefused` | The map refused an exchange. Nothing that holds the secret presents a wrong one |
| `JdwillmsenMinecraftMapServiceExchangeFromOutside` | An exchange came over a port-forward or from an address with no business at the internal port, whether or not it was let in |
| `JdwillmsenMinecraftMapServiceExchangeRate` | More sessions were issued in an hour than `alert.maxExchangesPerHour` |

When `ChecksFailing` fires: read the last Job's log
(`kubectl logs -n jdwillmsen-prd job/<the last job>`) for the line whose
status is `fail`; its `reason` says what and its `measures` how far.
`page-errors` gives the count for each of the page's scripts and the line
of the first. `exchange` failing means the job and the map are not reading
the same Secret, or the map started before its Secret: see above. A log
with no last `run` line is a run that was killed.

### Who has to approve what

Two separate approvals, both the owner's.

1. **The scheduled checks.** Enabling them is the owner's decision, made
   by merging step two.
2. **Every run from outside the cluster.** The runner can also be run from
   a developer's or an agent's machine, before and after a rollout: it
   reads the Secret through `kubectl` into its own memory, exchanges it
   over a port-forward to the internal port, and drives a browser against
   the public hostname. Each such run against production needs the
   owner's approval, each time, before it starts. An approval for one run
   is not one for the next, and an agent does not start one on its own
   judgment. The runner requires `--approved-by <who>@<when>`, which is
   free text nothing can check, and the map writes it on its audit line
   for the exchange. Every such run also shows:
   `JdwillmsenMinecraftMapServiceExchangeFromOutside` fires.

The procedure is in the map's README. It has been exercised against the
suite's harness only.

## NetherNet transition

The server runs `transport=nethernet`. Not everything that reads its health
learned that, so which signals to trust depends on who is asking.

**Kubelet probes work.** Every probe the `minecraft-bedrock` subchart renders is
the same exec, `mc-monitor status-bedrock` at `127.0.0.1:serverPort`. The
image's mc-monitor (1.21.2) runs it with `-protocol auto`, which tries NetherNet
first and falls back to RakNet after 3 seconds, so it passes on a NetherNet
server. The pod is Ready, and the jobs gated on Ready (`scheduled-restart`,
`backup`, `census-snapshot`, `deploy-announce`) run. Check one by hand:
`kubectl exec <pod> -c <server> -- mc-monitor status-bedrock --host 127.0.0.1 --port 31132`.

**The exporter works from image 2026.11.1 (mc-monitor 1.21).** The `mc-monitor`
sidecar runs `export-for-prometheus`, which now takes the same `auto` path. On an
older image it pings over RakNet only: `minecraft_status_healthy` is 0 for a
server that is up, and the series carries no `server_version`. A rollback of the
image tag brings that back, so nothing should alert on `minecraft_status_*`.
Its readers are the dashboard panels and the agent's `!online` and `!version`.

**Read these instead.**

| Signal | Source | Says |
|---|---|---|
| Pod container readiness | `kube_pod_container_status_ready` | the server answers on loopback |
| `JdwillmsenMinecraftUnreachable` | blackbox TCP connect to the signaling NodePort | a player can reach the port |
| `JdwillmsenMinecraftUnjoinable` | `mc_joinprobe_joinable`, `mc_joinprobe_server_info{version}` | the signaling endpoint answers and what version it advertises |
| `JdwillmsenMinecraftJoinProbeStale` | `mc_joinprobe_last_joinable_timestamp_seconds`, `mc_joinprobe_joinable` | the probe has stopped checking: it still reads joinable, but no handshake has completed for over 3 minutes, held for 10 |

**Startup is on; liveness stays off on purpose.** The startup probe only acts
while the server has not come up, and it gives up after about 20 minutes, which
outlasts the first eligible `listenerWatchdog` run and one missed run. Liveness
is the owner's call (2026-11-11): the subchart hardcodes a 1s probe timeout with
3 failures and does not let a chart change either, so a stalled tick (a
backup's `save hold`, a GC pause, a node hang) would let the kubelet SIGKILL a
LevelDB world that has a corruption history. Tuning liveness needs the workload
template vendored out of the subchart, after which Renovate can no longer bump
it. See the comment above `minecraft-bedrock.startupProbe` in `values.yaml`.

**`publishNotReadyAddresses` stays on.** The pod is Ready today, but a single
failed readiness exec would otherwise empty the NetherNet Service's endpoints
and cut every player off for as long as it lasted.

**A restart in place can leave no listener.** A NetherNet server binds its
signaling port once, at start. After a container restart without a new pod (the
nightly restart, a crash, an OOM kill) TIME_WAIT sockets from the old process
can make that bind fail silently, and the server then runs for hours with
nothing listening. `listenerWatchdog` (`templates/listener-watchdog.yaml`)
stops the server again once the sockets have expired; `JdwillmsenMinecraftUnreachable`
is what pages if it does not recover. A run that cannot read the server pod
from the API logs `state_unknown`, fails its Job and touches nothing. `crew-lab`
has the same watchdog;
`proving-grounds` and `fwb-seed` have none.

The `crew-lab`, `proving-grounds` and `fwb-seed` charts share the probe
behaviour above and point here from their `values.yaml`.

## Unjoinable heartbeat

The alerts above all leave from this cluster, over this uplink. The heartbeat
(`templates/heartbeat.yaml`, off until `heartbeat.enabled`) is the one signal
that survives losing either: a pod pings a
[Healthchecks.io](https://healthchecks.io/docs/) check while the join probe's
reading is joinable and under 3 minutes old, at most 5 minutes apart, and the
service emails the owner when the pings stop. With Period 5 minutes and Grace
Time 30 minutes on the check, the alert goes out 30 to 36 minutes after the last
join that worked, or up to about 38 if the probe freezes while still reporting
joinable. Only success is sent, with no body.

**The alert is an email** from Healthchecks.io, the standard integration on the
check; send it a test notification when the check is created and see it arrive
on the phone. An email may not wake a sleeping phone. Optionally, a push
integration can be added to the check in Healthchecks.io's own settings. Alerts
are sent once, and hourly or daily email reminders while a check is down are off
until turned on under Account Settings, Email Reports.

The alert means "no good reading for 30 minutes", so it also covers the join
probe, the heartbeat pod, the cluster, its node, power or internet link being
down. A restart, a backup, the census or an ordinary update is over long before
that.

**The address is a credential**: whoever has it can keep the check green. It
lives in Vault at `minecraft-fwb`, property `healthchecks_ping_url`, and the
script logs only an error's type. Write the value to Vault before setting
`heartbeat.enabled`. `patch` it in; a `put` would drop the other properties.

**Planned maintenance.** Under 30 minutes, do nothing. Longer, pause the check
on the site. A paused check resumes on the next ping, so it re-arms by itself
once players can join again; if the server comes up and goes down again during
the work, pause it again. To keep it paused regardless, set "Ignore the ping,
stay in the paused state" under its Filtering Rules, and remember to resume it.

**What it cannot see.** The probe asks the NetherNet signaling endpoint from
inside the network. A broken gameplay UDP route, port forward, DNAT or public
address, a failing Xbox sign-in, or a version the clients have moved past
(`joinProbe.protocol` is unset) all leave it green. The agent's and bots'
sessions are not added as a second condition: they dial the same LAN address,
so they say nothing about the public route, a session already up outlives a
route that stops taking new ones, and a held Microsoft account would mail
"down" about a server anyone can join.

**Why it reads the probe directly.** Asking Prometheus for the same series needs
a new egress rule to `monitoring` and makes a Prometheus restart look like an
outage. An always-firing alert routed from Alertmanager to the check needs
configuration in the platform repository and relies on repeat timing for the
ping.

## Save holds and stops

A `stop` sent while world saving is paused never finishes: the server stops
reading its console, so nobody can resume it. Three things pause saving -- the
backup, the census snapshot and the bridge's map snapshots -- and three things
stop the server -- the nightly restart, the version check and the listener
watchdog. Every one of those jobs goes through one lock
(`templates/_save-hold.tpl`):

- a Lease, `<release>-save-hold`, that each job takes before it pauses or stops
  and gives back after its resume or at exit. It lapses `saveHold.exitGraceSeconds`
  after the job's own deadline, so a killed holder's last resume lands before
  anyone else can hold, and nobody is blocked for much longer than it could have
  run. A job that may have delivered a stop keeps the Lease until it sees the
  server restart or the Lease lapses, so nothing pauses saving under a server
  that is still shutting down;
- the bridge's `mc_console_bridge_snapshot_resume_owed` gauge, read in the same
  exec as the hold or the stop, since the bridge has no kube credentials. Map
  snapshots never take the Lease: one that starts in the milliseconds between
  that read and the command is not held back. Before a stop the job sends
  `save resume`, so a pause that lands before it costs one torn map snapshot.
  A pause that lands between that resume and the stop leaves the stop waiting
  on it until the bridge's own resume ends the snapshot; if that resume never
  comes, the hold-wedge watchdog kills the server. The window is left open:
  closing it would mean the bridge taking the Lease, and it has no kube
  credentials.

While either is held, the nightly restart waits `saveHold.waitSeconds` (10
minutes) and then skips the night; the version check and the listener watchdog
skip and try on their next run. A skip logs `skipped_hold` with the holder and
raises the warning `JdwillmsenMinecraftStopSkippedForSaveHold`. The backup
copies cold and the census skips its snapshot rather than pausing on top of
another holder, and neither resumes a pause it did not take.

A resume the bridge owes keeps the gauge at 1, and every stop and quiesced
backup is skipped meanwhile; `JdwillmsenMinecraftSaveResumeOwed` pages for it
after ten minutes. The bridge pays the debt once the server logs a resume or a
fresh start after the pause began, so a debt left by a server-only restart
clears by itself, and `tools/mc run save resume` clears any other. The hold-wedge watchdog
deliberately ignores the lock: it is the way out of a hold nobody will resume.

## Off-site copy

Off by default (`backup.offsite.enabled: false`, which renders nothing). When
on, a CronJob (`<release>-backup-offsite`, 05:10 UTC) copies the newest
`backup.offsite.keep` archives (2) and their `.meta` files from the backup
claim, mounted read-only, to the owner's personal Google Drive. The files are
encrypted client-side by rclone crypt, so Drive holds only ciphertext under
`jdwlabs-offsite/world/`; the database dumps share that folder.

- **Config**: Secret `rclone-offsite-drive` (key `drive.conf`), rendered by an
  ExternalSecret from Vault `kv/rclone-offsite`, property `drive_conf`. It
  defines `offsite-drive` (type drive, scope `drive.file`) and
  `offsite-drive-crypt` (crypt over `offsite-drive:jdwlabs-offsite`).
- **Size budget**: `backup.offsite.driveBudgetBytes` caps the whole folder,
  `driveWorldBudgetBytes` caps `world/` within it so the database dumps always
  have the rest, and `driveMinFreeBytes` is the free space the account must keep
  after the upload, on top of what of that rest the dumps have not used yet.
  All are plain bytes. A run that would break either, or cannot read them,
  uploads nothing and fails.
- **Same OAuth client**: under the `drive.file` scope the budget only counts
  files the same OAuth client created, so the database dump job and this job
  must share one `client_id`; both come from `kv/rclone-offsite` `drive_conf`.
- **Source check**: an archive is not uploaded if it is under
  `backup.minBytes`, does not decompress, or is smaller than the off-site file
  of the same name, so a damaged local file cannot replace a good copy.
- **Success** is the copy listed at exactly the source size and at least
  `backup.minBytes`. Only then are files in `world/` outside the newest set
  deleted, permanently and by exact name; nothing outside `world/` is touched.
- **Expiry hold**: nothing is deleted, and the Job fails, while the newest
  archive's `.meta` has no chunk count, counts more than
  `backup.retention.regressPercent` under the most held off-site, or records
  chunks in the world-loss ledger. An acknowledged `baseline`
  ([Backup retention](#backup-retention)) releases the two chunk-count holds,
  not the ledger one: each `.meta` keeps the ledger total of its night, so acknowledge the loss
  in the map (without a verified restore, only after the owner's yes) (`POST
  /internal/v1/world/acknowledge`, [World chunk loss](#world-chunk-loss)), and the hold ends
  with the next archive taken after that.
- **Held copies** accumulate until `world/` fills its share. Once the hold is
  lifted, a run short of room deletes older copies before uploading, keeping
  `keep` of them with the best among those.
- **Speed**: `backup.offsite.bandwidthLimit` caps the upload.
- **Metrics**: `backup_job=<release>-backup-offsite`, `artifact="world"`, from
  an exporter on port 9104, plus `offsite_remote_used_bytes` and
  `offsite_remote_free_bytes`. A failed run keeps the last good freshness value.
- **Enabling**:
  1. Keep the two crypt passwords somewhere outside the cluster and its Vault,
     such as a password manager. Without them the copies cannot be read, and
     losing the cluster is when they are needed.
  2. With the same `drive_conf`, copy one archive up by hand, download it to
     another machine, decrypt it and open it.
  3. Create the Vault document, set the flag, and wait for the ExternalSecret
     to read `SecretSynced` before the 05:10 run.

Tested by `tools/tests/test-backup-offsite.sh` (needs docker).

## Tests

An alert below `critical` needs `tenant: jdwillmsen`, or it reaches the AI-SRE
relay and not Discord.

```bash
tools/tests/test-world-integrity-alerts.sh   # promtool unit tests for the rules above
tools/tests/test-tick-rate-alerts.sh
tools/tests/test-join-probe-alerts.sh        # the join probe's alerts: stuck, unjoinable, restarting, gone
tools/tests/test-fwb-alert-tenant.sh         # every alert below critical carries the label that reaches Discord
tools/tests/test-deploy-announce.sh          # the deploy-announce hook's decisions and digests
tools/tests/test-map.sh                      # the map's exposure, the pack's init step, the map and live alerts, the browser checks
tools/tests/test-map-admin.sh                # the map's admin alerts and their Loki copy
tools/tests/test-map-renderer.sh             # what the renderer copy jobs may touch, and their script's refusals
tools/tests/test-world-guard.sh              # the checker's unit tests; the guard and sidecar in both Bedrock charts
tools/tests/test-world-guard-alerts.sh       # promtool for the Held page; the would_hold line against its Loki rule
tools/tests/test-world-restore.sh            # what the restore tool's pods may touch
tools/tests/test-hold-wedge-watchdog.sh      # each gate that holds back killing a server stuck mid-stop
tools/tests/test-save-hold.sh                # the lock every pauser and stopper shares, and its wiring
tools/tests/test-backup-offsite.sh           # the off-site copy's guards, run in the pinned rclone image
tools/tests/test-backup-monthly.sh           # monthly copies: choose, skip a bad night, expire after 12 months
```

Every `tools/tests/test-*.sh` is discovered and run by CI. The alert suites skip
themselves with a message when `promtool` is not on `PATH`, so a local pass is
not evidence on its own.

## Backup missed

`JdwillmsenMinecraftBackupMissed` fires about 06:15 UTC when the 04:00 run has
not succeeded: it failed, is still hanging, or was never started. Nothing is
lost by that alone. What is at risk is the next loss: a restore now would go
back to the last good archive, and players would lose what they did since.

```bash
kubectl -n jdwillmsen-prd get cronjob jdwillmsen-minecraft-fwb-prd-backup
kubectl -n jdwillmsen-prd get jobs,pods | grep minecraft-fwb-prd-backup
```

- A failed Job: read its pod's log and events.
- A Job still shown as running blocks every later one. Read its pod's events and
  log before doing anything to it: it may be holding the server's saves, and a
  node that hung leaves a pod that only looks alive.
- No Job for tonight and none running: check the CronJob's events.

Do not delete archives or change the backup volume while finding out.

Once the cause is fixed, a run made by hand takes the backup and clears the
alert:

```bash
kubectl -n jdwillmsen-prd create job --from=cronjob/jdwillmsen-minecraft-fwb-prd-backup \
  jdwillmsen-minecraft-fwb-prd-backup-manual-$(date -u +%Y%m%d%H%M)
```

Do not run it:

- while another backup Job is running: the CronJob's one-at-a-time rule does not
  stop a Job made by hand, and each run clears the other's working copy as it
  starts;
- in the hour before 04:00 UTC: the nightly run would clear the working copy of
  one still going;
- while a world-loss or corruption alert is firing ([World chunk
  loss](#world-chunk-loss)): it would add a damaged archive;
- around the other jobs that use the world or its archives: the off-site copy
  (05:10 UTC), the chunk census (05:40) and the scheduled restart (16:40);
- with players on, if it can wait. Saving is paused while it copies.
