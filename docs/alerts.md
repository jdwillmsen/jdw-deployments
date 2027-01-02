# Alerts: what to do

Crew lab and FWB alerts link to an entry here. The heading is the alert's first line; **More**
opens the longer runbook.

**Never, for any FWB alert:** delete the FWB server pod, run `kubectl rollout restart` on it, or
restart it while players are on. Both of the first two can lose the world.

**If the server log says `Read-only file system`:** do not stop, restart or delete anything, even
with nobody online. The world must be [copied off the
disk](minecraft-fwb-joinability-runbook.md#volume-read-only) first. Pause the restart jobs too
(step 1 there), and switch them on again with its step 4.

**Before anyone restarts, starts, stops or deletes a game server, ask: Is planned work running? Is
anybody playing?** This goes for the steps in the linked runbooks too.

Commands only read. Run them on the devbox, or paste one to an agent.

## Urgent (critical)

### Players cannot connect to FWB

`JdwillmsenMinecraftUnreachable`

- **You notice:** Nobody can connect to FWB.
- **Means:** The server port has not answered for 5 minutes.
- **Urgency:** Now.
- **Do nothing if:** it began just after the 16:40 UTC daily restart and clears within 15 minutes; a watchdog restarts a server that came back but is not listening.
- **First step:** ask: is planned work running, is anybody playing? Then check the server. `NotFound`? See [server is gone](#the-fwb-server-is-gone).

  ```bash
  kubectl -n jdwillmsen-prd get pod jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -o wide
  ```

  Before anything restarts it, read its log for `Read-only file system` (see the top of this page).

- **Fixed when:** the alert resolves and you can join.
- **More:** [server is down](minecraft-fwb-joinability-runbook.md#unreachable-the-server-is-down)

### Players cannot join FWB

`JdwillmsenMinecraftUnjoinable`

- **You notice:** Players say they cannot get in.
- **Means:** The join check failed more than half of the last 10 minutes.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Then try to join and read the check. Server missing? See [server is gone](#the-fwb-server-is-gone).

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-join-probe --tail=5
  ```

- **Fixed when:** the log shows `join_probe_ok` and the alert resolves.
- **More:** [nobody can join](minecraft-fwb-joinability-runbook.md#first-question-what-does-the-probe-say)

### FWB may have stopped saving the world to disk

`JdwillmsenMinecraftSaveResumeOwed`

- **You notice:** Nothing in game.
- **Means:** Saving was paused for a map copy and not confirmed resumed for 10 minutes. Recent changes are lost if the server dies.
- **Urgency:** Now.
- **First step:** the last line should be `Changes to the world are resumed`. If it is `Saving...` or nothing, follow the runbook; do not restart. Before any later restart, ask: planned work, anybody playing?

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock --since=1h | grep -aE "Saving\.\.\.|Changes to the world are resumed" | tail -3
  ```

- **Fixed when:** the alert resolves (the bridge keeps retrying).
- **More:** [save holds and stops](../charts/minecraft-fwb/README.md#save-holds-and-stops)

### The FWB map is about to stop keeping its daily history

`JdwillmsenMinecraftMapHistoryVolumeNearlyFull`

- **You notice:** Nothing yet; the game is fine.
- **Means:** Map history storage is over 90% full. When full, no more days are kept.
- **Urgency:** Can wait until morning; do it that day.
- **First step:** tell an agent: "Make the FWB map history storage bigger." It is a chart change (`map.history.persistence.size`) and grows without downtime. To check the size:

  ```bash
  kubectl -n jdwillmsen-prd get pvc jdwillmsen-minecraft-fwb-prd-map-history
  ```

- **Fixed when:** the alert resolves after the bigger size is live.

### FWB cannot write to its disk: touch nothing, copy the world first

`JdwillmsenMinecraftWorldVolumeReadOnly`

- **You notice:** Players may be unable to join.
- **Means:** The disk went read-only. A restart or remount can start a repair that drops world files.
- **Urgency:** Now.
- **First step:** do not stop, restart or delete anything, even with nobody online. Ask: is planned
  work running, is anybody playing? Pause the restart jobs ([volume
  read-only](minecraft-fwb-joinability-runbook.md#volume-read-only)), copy the world off the disk,
  then involve the owner.

  ```bash
  kubectl -n jdwillmsen-prd get pod jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0
  ```

- **Fixed when:** the world is copied, the disk is writable again and the owner has agreed the way
  forward. The alert clearing alone does not show this. The restart jobs are switched on again.
- **More:** [copy the world off](minecraft-fwb-joinability-runbook.md#volume-read-only)

### FWB is down and stuck on an old setup

`JdwillmsenMinecraftServerStaleRevision`

- **You notice:** Nobody can join.
- **Means:** The server is not ready and will not move to its newer setup by itself.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Read the log: if it says
  `Read-only file system`, touch nothing. Check no backup or map copy is running (a stop never
  finishes while saving is paused). Then follow the runbook: announce, wait 120 seconds, confirm
  nobody is on, and only then `stop`. Never delete the pod or `rollout restart`.

  ```bash
  kubectl -n jdwillmsen-prd get jobs
  ```

- **Fixed when:** the alert resolves and you can join.
- **More:** [stuck on an old setup](minecraft-fwb-joinability-runbook.md#superseded-revision)

### FWB is held closed because world files look damaged

`JdwillmsenMinecraftWorldGuardHeld`

- **You notice:** Nobody can join.
- **Means:** The world guard found missing or damaged files and is holding the server so they are not repaired away.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Do not delete the pod. Pause
  the nightly backup and the restart jobs (step 1 of [world chunk
  loss](../charts/minecraft-fwb/README.md#world-chunk-loss)) and switch them on again with its
  last step when this is fixed. Read which files are damaged. Restore a good world (preferred,
  see the [restore runbook](minecraft-fwb-restore-runbook.md)); accepting the damage loses those
  parts and is the owner's call. Restore or accept within 24 hours.

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c world-guard | tail -3
  ```

- **Fixed when:** the world is restored, or the owner accepted the loss, you can join, and the
  nightly backup and restart jobs are switched on again.
- **More:** [world guard held](../charts/minecraft-fwb/README.md#world-guard-held)

### FWB started with damaged world files and may drop part of the world

`JdwillmsenMinecraftWorldGuardWouldHold`

- **You notice:** Nothing at first; parts of the world may go.
- **Means:** The world guard saw damage but is set to warn only, so the server started and will repair the damage away.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Do not restart the server. Pause
  the nightly backup and the restart jobs (step 1 of [world chunk
  loss](../charts/minecraft-fwb/README.md#world-chunk-loss)) so a good copy is not rotated away,
  then restore.

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c world-guard | tail -3
  ```

- **Fixed when:** the world is restored and checked. The alert clears by itself about 30 minutes
  after the warning line. The nightly backup and restart jobs are switched on again.
- **More:** [world guard held](../charts/minecraft-fwb/README.md#world-guard-held)

### FWB says its world files are damaged

`JdwillmsenMinecraftWorldCorruptionReported`, `JdwillmsenMinecraftWorldCorruptionLogged`

- **You notice:** Maybe nothing yet; parts of the world may be gone.
- **Means:** The server logged damaged world data. The repair it runs drops what it cannot find, so a clean start is not a healthy world.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Do not restart or delete the
  server. Pause the nightly backup and the restart jobs (runbook, step 1), then measure what is
  missing. You may get this twice, once from each of two checks.

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock --since=6h | grep -aE "NOT OK|Level corruption" | tail -5
  ```

- **Fixed when:** the world is checked or restored. The alert clears with time, which proves
  nothing. The nightly backup and restart jobs are switched on again.
- **More:** [world chunk loss](../charts/minecraft-fwb/README.md#world-chunk-loss)

### Part of the FWB world has disappeared

`JdwillmsenMinecraftWorldChunksLost`

- **You notice:** Builds or land missing, replaced by fresh terrain.
- **Means:** World parts that existed before are gone. Walking there rebuilds them empty.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Do not restart the server. Pause
  the nightly backup and the restart jobs (runbook, step 1), then use the dashboard to see how much
  is gone before restoring.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | tail -30
  ```

- **Fixed when:** the world is restored and checked, or the owner accepted the loss in the map. The
  nightly backup and restart jobs are switched on again.
- **More:** [world chunk loss](../charts/minecraft-fwb/README.md#world-chunk-loss)

### The FWB world has become smaller

`JdwillmsenMinecraftWorldChunkCountDropped`

- **You notice:** Maybe nothing yet; builds may be missing.
- **Means:** The world holds fewer parts than it did in the last day. After a deliberate restore this is expected.
- **Urgency:** Now, unless you just restored an older world.
- **Do nothing if:** an older world was restored on purpose.
- **First step:** ask: is planned work running, is anybody playing? If not a planned restore, do not
  restart the server, pause the nightly backup and the restart jobs (runbook, step 1) and compare
  with the latest backup.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | tail -30
  ```

- **Fixed when:** the world is checked. The alert also clears after a day on its own. The nightly
  backup and restart jobs are switched on again.
- **More:** [world chunk loss](../charts/minecraft-fwb/README.md#world-chunk-loss)

### The newest FWB backup is smaller than usual

`JdwillmsenMinecraftWorldArchiveShrank`

- **You notice:** Nothing yet.
- **Means:** The newest backup is clearly smaller than the past week's, which may mean the world lost data.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Pause the nightly backup and the
  restart jobs (runbook, step 1). Then look for damage lines in the server log and check the map's
  chunk count. Do not delete any backup.

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock --since=6h | grep -aE "NOT OK|Level corruption" | tail -5
  ```

- **Fixed when:** the loss is ruled out or restored. The alert stops by itself after a few days even
  if nothing was repaired. The nightly backup and restart jobs are switched on again.
- **More:** [world chunk loss](../charts/minecraft-fwb/README.md#world-chunk-loss)

### The newest FWB backup may not be restorable

`JdwillmsenMinecraftWorldArchiveUnquiesced`

- **You notice:** Nothing yet; a restore could fail.
- **Means:** The backup was copied while the server was writing, so it may be torn.
- **Urgency:** Now.
- **First step:** do not delete older backups. Read the backup log for why saving was not paused
  (`the hold no longer covered it` means a server stop released it).

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-backup
  ```

- **Fixed when:** a newer backup was taken properly.
- **More:** [restore runbook](minecraft-fwb-restore-runbook.md)

### The newest FWB backup holds less world than an older one

`JdwillmsenMinecraftWorldArchiveChunksDropped`

- **You notice:** Nothing yet; builds may be missing.
- **Means:** The newest backup has fewer world parts than the best one still kept.
- **Urgency:** Now.
- **First step:** ask: is planned work running, is anybody playing? Delete no backup. Old backups
  are kept while this fires. Check the backup job log for `could not read`, which can make this
  false, then pause the nightly backup and the restart jobs (step 1 of [world chunk
  loss](../charts/minecraft-fwb/README.md#world-chunk-loss)) and follow the rest of it.

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-backup
  ```

- **Fixed when:** a newer backup matches the best one, or the owner accepted the smaller world.
  The nightly backup and restart jobs are switched on again.
- **More:** [backup retention](../charts/minecraft-fwb/README.md#backup-retention)

### The FWB disk is filling fast and the server will stop

`JdwillmsenMinecraftWorldVolumeFillingFast`

- **You notice:** Nothing yet; the server will stop when the disk is full.
- **Means:** At the recent rate the world disk is full within 2 hours, which stops the server and can damage the world.
- **Urgency:** Now.
- **First step:** ask: is planned work running (a restore writes a lot), is anybody playing? Find
  what is growing. Delete nothing and do not restart the server until you know. Pause the
  restart jobs (step 1 of [volume
  read-only](minecraft-fwb-joinability-runbook.md#volume-read-only)) and switch them on again
  once the disk has room. If the log says `Read-only file system`, touch nothing.

  ```bash
  kubectl -n jdwillmsen-prd exec jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock -- sh -c 'du -xh /data | sort -h | tail'
  ```

- **Fixed when:** free space stops falling; check how much is left. The restart jobs are
  switched on again.
- **More:** [world volume filling fast](../charts/minecraft-fwb/README.md#world-volume-filling-fast)

## FWB server and checks

### The FWB join check is stuck and still says all is well

`JdwillmsenMinecraftJoinProbeStale`

- **You notice:** Nothing.
- **Means:** The join check froze on "joinable", so a real outage would not alert.
- **Urgency:** Check you can join; the fix can wait until morning.
- **First step:** read the check. An agent can replace the join check pod, never the server.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-join-probe --tail=5
  ```

- **Fixed when:** new `join_probe_ok` lines appear.
- **More:** [joinability](minecraft-fwb-joinability-runbook.md#what-the-alerts-mean)

### The FWB join check has stopped reporting

`JdwillmsenMinecraftJoinProbeMissing`

- **You notice:** Nothing.
- **Means:** No join check results for 15 minutes.
- **Urgency:** Check you can join; the fix can wait until morning.
- **First step:** see if the join check is running.

  ```bash
  kubectl -n jdwillmsen-prd get deploy jdwillmsen-minecraft-fwb-prd-join-probe
  ```

- **Fixed when:** the alert resolves.
- **More:** [joinability](minecraft-fwb-joinability-runbook.md#what-the-alerts-mean)

### The FWB connection check has stopped reporting

`JdwillmsenMinecraftProbeMissing`

- **You notice:** Nothing.
- **Means:** No connection check results for 15 minutes, so "Players cannot connect" cannot fire.
- **Urgency:** Can wait until morning if you can join.
- **First step:** see if the check is still defined.

  ```bash
  kubectl -n jdwillmsen-prd get probe jdwillmsen-minecraft-fwb-prd-nethernet
  ```

- **Fixed when:** the alert resolves.

### The FWB login test has not succeeded for hours

`JdwillmsenMinecraftAgentSessionStale`

- **You notice:** The helper bot may be missing from the game.
- **Means:** It rejoins every 6 hours to prove real accounts can join, and has not for over 15 hours.
- **Urgency:** Now if you cannot join, else morning.
- **First step:** try to join, then read the bot's events (this filter hides sign-in codes).

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-server-agent -c agent --tail=500 | jq -R -r 'fromjson? | .event // empty' | tail
  ```

- **Fixed when:** the log shows `spawned`.
- **More:** if it repeats `auth_rejected`, [sign the bot in again](minecraft-fwb-agent-reauth-runbook.md)

### FWB is running slow for players

`JdwillmsenMinecraftTickRateDegraded`

- **You notice:** Lag: slow mobs, farms and redstone.
- **Means:** The 30 minute average is under 17 of 20 steps a second.
- **Urgency:** Can wait.
- **Do nothing if:** the 16:40 UTC daily restart is near; it usually fixes this. The 30 minute average takes a while to recover.
- **First step:** see who is on. Never restart with players on.

  ```bash
  tools/mc players
  ```

- **Fixed when:** the alert resolves.

### Nobody is measuring how fast FWB is running

`JdwillmsenMinecraftTickRateUnmeasured`

- **You notice:** Nothing.
- **Means:** No fresh speed reading for 15 minutes, usually the helper bot or console link, not the game.
- **Urgency:** Can wait until morning.
- **Do nothing if:** it follows the daily restart and clears.
- **First step:** check both are running.

  ```bash
  kubectl -n jdwillmsen-prd get pods | grep -E "server-agent|minecraft-bedrock"
  ```

- **Fixed when:** the alert resolves.

### FWB skipped a restart because saving was paused

`JdwillmsenMinecraftStopSkippedForSaveHold`

- **You notice:** Maybe nothing; maybe nobody can connect.
- **Means:** A restart job saw saving paused and left the server running. The daily restart waits until tomorrow; the watchdog and version check try again.
- **Urgency:** Now if you cannot join, else it can wait.
- **Do nothing if:** you can join and it happened once, during the backup (04:00 UTC) or mob count (05:40 UTC).
- **First step:** try to join, then see whether one of those jobs is running.

  ```bash
  kubectl -n jdwillmsen-prd get jobs
  ```

- **Fixed when:** it resolves about an hour after the last skip.
- **More:** [save holds and stops](../charts/minecraft-fwb/README.md#save-holds-and-stops)

### The FWB dashboard is showing old animal and monster counts

`JdwillmsenMinecraftCensusStale`

- **You notice:** Old numbers on the dashboard.
- **Means:** The animal and monster counts are over 48 hours old.
- **Urgency:** Can wait until morning.
- **First step:** check the nightly count job (05:40 UTC).

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-census
  ```

- **Fixed when:** the alert resolves after a good run.

### The FWB dashboard has no animal and monster counts

`JdwillmsenMinecraftCensusNeverReported`

- **You notice:** Empty count panels.
- **Means:** No counts have arrived in over 48 hours of running.
- **Urgency:** Can wait until morning.
- **First step:** check the nightly count job (05:40 UTC).

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-census
  ```

- **Fixed when:** the panels show numbers.

### FWB world warnings may be deaf: the console link is down

`JdwillmsenMinecraftConsoleLinkDown`

- **You notice:** Nothing; the helper bot may stop answering.
- **Means:** For 15 minutes the console link to the server has been down or not reporting. The
  paused-saving warning and one world damage warning hear only through it.
- **Urgency:** Same day; read the server log now.
- **Do nothing if:** the server was switched off for planned work.
- **First step:** look for damage lines (the other damage warning reads the log directly), then read
  the link's own log. Do not restart FWB for this. Before any restart ask: planned work, anybody
  playing?

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock --since=6h | grep -aE "NOT OK|Level corruption" | tail -5
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c console-bridge --tail=20
  ```

- **Fixed when:** the alert resolves. Then check saving was resumed (see [saving may have
  stopped](#fwb-may-have-stopped-saving-the-world-to-disk)): what was printed meanwhile may be missed.

## FWB world and backups

Pausing the nightly backup and the restart jobs is step 1 of [world chunk loss](../charts/minecraft-fwb/README.md#world-chunk-loss). **Switch them on again**
(last step there) once the world is restored and checked, no loss was found, or the owner accepted the
loss. While the backup is paused there are no new backups, and "The FWB world was not backed up"
stays silent.

### The FWB world was not backed up

`JdwillmsenMinecraftBackupMissed`

- **You notice:** Nothing.
- **Means:** A nightly backup that was due has not succeeded. A restore now would lose what players did since the last good one.
- **Urgency:** Same day.
- **First step:** read the last backup job. Do not delete older backups or run one by hand while a
  world damage alert is firing.

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-backup
  ```

- **Fixed when:** a backup succeeds. A paused backup job also clears this alert.
- **More:** [backup missed](../charts/minecraft-fwb/README.md#backup-missed)

### FWB world damage checks have stopped

`JdwillmsenMinecraftWorldNotCensused`

- **You notice:** Nothing.
- **Means:** The world is not being counted, so lost world parts would not alert. Damaged world
  files can cause this.
- **Urgency:** Read the server log for damage now; the rest the same day.
- **First step:** look for damage lines in the server log, then read the map and console bridge
  logs. Do not restart the game server. If there are damage lines, follow [FWB says its world
  files are damaged](#fwb-says-its-world-files-are-damaged).

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock --since=6h | grep -aE "NOT OK|Level corruption" | tail -5
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | tail -30
  ```

- **Fixed when:** the map log shows a new successful count.
- **More:** [world chunk loss](../charts/minecraft-fwb/README.md#world-chunk-loss)

### Old FWB backups are being kept on purpose

`JdwillmsenMinecraftWorldArchiveRetentionHeld`

- **You notice:** Nothing.
- **Means:** Old backups are not being deleted, usually to protect a good copy. Storage fills meanwhile.
- **Urgency:** Same day; now if the reason is lost world.
- **First step:** read the reason: `world-loss-ledger` or `chunk-regression` means world may be
  missing; `chunks-unknown` means there was no fresh world count when the backup was taken. Delete
  no backup by hand.

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-backup
  ```

- **Fixed when:** the alert resolves.
- **More:** [backup retention](../charts/minecraft-fwb/README.md#backup-retention)

### Cleaning up old FWB backups failed

`JdwillmsenMinecraftWorldArchiveRetentionFailed`

- **You notice:** Nothing.
- **Means:** The backup was written, but removing old ones failed and nothing was deleted.
- **Urgency:** This week.
- **First step:** read the latest backup job's log for the error. Delete no backup by hand.

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-backup
  ```

- **Fixed when:** a later backup cleans up without an error.
- **More:** [backup retention](../charts/minecraft-fwb/README.md#backup-retention)

### The FWB backup storage is nearly full

`JdwillmsenMinecraftWorldBackupClaimFilling`

- **You notice:** Nothing.
- **Means:** Backup storage is nearly full; once full, every backup fails.
- **Urgency:** This week.
- **First step:** see whether old backups are being held on purpose, and why. Then have an agent
  raise `backup.size`. Delete no backup by hand.

  ```bash
  kubectl -n jdwillmsen-prd get pvc | grep backup
  ```

- **Fixed when:** the alert resolves.
- **More:** [backup retention](../charts/minecraft-fwb/README.md#backup-retention)

### No monthly FWB backup copy has been kept

`JdwillmsenMinecraftWorldMonthlyBackupMissing`

- **You notice:** Nothing.
- **Means:** No backup from this month (or last, early on) passed the checks to be kept long term.
- **Urgency:** This week.
- **First step:** read the backup job log for why no backup passed. Restoring is covered by the
  [restore runbook](minecraft-fwb-restore-runbook.md).

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep minecraft-fwb-prd-backup
  ```

- **Fixed when:** the alert resolves.
- **More:** [backup retention](../charts/minecraft-fwb/README.md#backup-retention)

## FWB web map

### A new admin sign-in key was added to the FWB map

`JdwillmsenMinecraftMapPasskeyAdded`, `JdwillmsenMinecraftMapPasskeyAddedLogged`

- **You notice:** A new admin key exists. You may get this twice.
- **Means:** A passkey for the map admin pages was confirmed.
- **Urgency:** Now, if nobody you know added it.
- **Do nothing if:** you or an operator you know just added one.
- **First step:** if unknown, ask that player to type `!map logout` in game; it removes their keys and sign-ins. To see it:

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | grep "passkey"
  ```

- **Fixed when:** you know who added it, or it is removed.
- **More:** [map admin access](../charts/minecraft-fwb/README.md#map-admin-access)

### A saved admin sign-in was turned away at the FWB map

`JdwillmsenMinecraftMapPasskeyLoginRefused`

- **You notice:** Nothing.
- **Means:** A real passkey was refused: possibly copied or reused, unconfirmed, or from someone no longer an operator.
- **Urgency:** Same day.
- **Do nothing if:** you know who tried and why.
- **First step:** read why (`result`).

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | grep "passkey login refused"
  ```

- **Fixed when:** no new refusals for 15 minutes.
- **More:** [map admin access](../charts/minecraft-fwb/README.md#map-admin-access)

### The FWB web map has stopped updating

`JdwillmsenMinecraftMapStale`

- **You notice:** The web map looks normal but its "updated" time is old.
- **Means:** No finished redraw for over 2 hours.
- **Urgency:** Can wait until morning.
- **First step:** read the map log.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | tail -30
  ```

- **Fixed when:** the "updated" time moves again.

### The FWB web map cannot install its drawing program

`JdwillmsenMinecraftMapRendererNotPinned`

- **You notice:** The map may be out of date or blank.
- **Means:** The drawing program could not be installed.
- **Urgency:** Can wait until morning.
- **First step:** read the map log for the reason.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | grep -i "renderer"
  ```

- **Fixed when:** the alert resolves.
- **More:** [earlier drawing program](../charts/minecraft-fwb/README.md#going-back-to-the-earlier-renderer)

### The FWB web map has not drawn anything since it started

`JdwillmsenMinecraftMapNeverRendered`

- **You notice:** The map is blank or missing.
- **Means:** No drawing has succeeded for 2 hours since the map started.
- **Urgency:** Can wait until morning.
- **First step:** read the map log.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | tail -30
  ```

- **Fixed when:** the map shows the world.

### The FWB web map is not keeping daily history, and missed days are lost

`JdwillmsenMinecraftMapHistoryMissed`

- **You notice:** A day is missing from map history.
- **Means:** No day kept for over 26 hours. A missed day cannot be kept later.
- **Urgency:** Morning, and do not leave it longer.
- **First step:** read the reason.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=24h | grep "map history not kept"
  ```

- **Fixed when:** the alert resolves.

### The FWB web map tried to save its daily snapshot and failed

`JdwillmsenMinecraftMapHistoryCaptureFailing`

- **You notice:** Nothing.
- **Means:** Saving today's map failed; it retries every refresh.
- **Urgency:** Can wait until morning.
- **Do nothing if:** it resolves by itself within an hour of the last failure.
- **First step:** read the reason.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | grep "map history not kept"
  ```

- **Fixed when:** no failure for an hour.

### The FWB map's history storage is filling up

`JdwillmsenMinecraftMapHistoryVolumeFilling`

- **You notice:** Nothing.
- **Means:** Map history storage is over 60% full. Nothing on it is deleted.
- **Urgency:** This week.
- **First step:** tell an agent: "Make the FWB map history storage bigger."

  ```bash
  kubectl -n jdwillmsen-prd get pvc jdwillmsen-minecraft-fwb-prd-map-history
  ```

- **Fixed when:** the alert resolves.

### The FWB map's history storage will be full within 60 days

`JdwillmsenMinecraftMapHistoryVolumeFullSoon`

- **You notice:** Nothing.
- **Means:** At last week's rate, map history storage fills within 60 days.
- **Urgency:** This week.
- **Do nothing if:** a map drawing program change just made one jump; check again in a week.
- **First step:** tell an agent: "Make the FWB map history storage bigger."

  ```bash
  kubectl -n jdwillmsen-prd get pvc jdwillmsen-minecraft-fwb-prd-map-history
  ```

- **Fixed when:** the alert resolves (can take days).

### The FWB web map no longer shows where players are

`JdwillmsenMinecraftMapLiveStale`

- **You notice:** No players or mobs on the web map.
- **Means:** No player position has reached the map for a long time. Only the map is affected.
- **Urgency:** Can wait until morning.
- **First step:** read the map log, then see whether the server is still printing position records.
  Do not restart the game server.

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock --since=5m | grep -ac MCMAP1
  ```

- **Fixed when:** players show on the map again.
- **More:** [live layer](../charts/minecraft-fwb/README.md#live-layer)

### The FWB web map has never shown live players

`JdwillmsenMinecraftMapLiveNeverStarted`

- **You notice:** No players or mobs on the web map.
- **Means:** The map has had no player position in the last hour, or it is not being read at all.
- **Urgency:** Can wait until morning.
- **First step:** see whether the server log names `mcmap live positions` at start and prints
  `MCMAP1` lines. The pack loads only when the server starts; do not restart it just for this.

  ```bash
  kubectl -n jdwillmsen-prd logs jdwillmsen-minecraft-fwb-prd-minecraft-bedrock-0 -c jdwillmsen-minecraft-fwb-prd-minecraft-bedrock --since=5m | grep -ac MCMAP1
  ```

- **Fixed when:** players show on the map.
- **More:** [live layer](../charts/minecraft-fwb/README.md#live-layer)

### The FWB web map failed its browser checks

`JdwillmsenMinecraftMapChecksFailing`

- **You notice:** The web map may be wrong.
- **Means:** The last automatic test of the web map failed or did not finish. The game is not affected.
- **Urgency:** Can wait until morning.
- **First step:** read the failed job's log: one line a check, with a reason.

  ```bash
  kubectl -n jdwillmsen-prd get jobs | grep map-checks
  ```

- **Fixed when:** a later run passes.
- **More:** [browser checks](../charts/minecraft-fwb/README.md#browser-checks)

### The FWB web map checks have stopped running

`JdwillmsenMinecraftMapChecksStale`

- **You notice:** Nothing.
- **Means:** No automatic test of the web map has started for longer than its schedule allows.
- **Urgency:** Can wait until morning.
- **First step:** see whether the job is paused or cannot start.

  ```bash
  kubectl -n jdwillmsen-prd get cronjob | grep map-checks
  ```

- **Fixed when:** a run starts.
- **More:** [browser checks](../charts/minecraft-fwb/README.md#browser-checks)

### The FWB web map checks have never run

`JdwillmsenMinecraftMapChecksNeverRan`

- **You notice:** Nothing.
- **Means:** The tests are switched on but none has ever started.
- **Urgency:** Can wait until morning.
- **First step:** see whether the job exists.

  ```bash
  kubectl -n jdwillmsen-prd get cronjob | grep map-checks
  ```

- **Fixed when:** a run starts.
- **More:** [browser checks](../charts/minecraft-fwb/README.md#browser-checks)

### The FWB web map refused a test sign-in

`JdwillmsenMinecraftMapServiceExchangeRefused`

- **You notice:** Nothing.
- **Means:** Something asked the map for a test sign-in with a wrong secret or a badly made request.
- **Urgency:** Same day.
- **First step:** read who was refused.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/jdwillmsen-minecraft-fwb-prd-map --since=1h | grep "map service session refused" | tail -5
  ```

- **Fixed when:** no new refusals.
- **More:** [browser checks](../charts/minecraft-fwb/README.md#browser-checks)

### A FWB map test sign-in was asked for from outside

`JdwillmsenMinecraftMapServiceExchangeFromOutside`

- **You notice:** Nothing.
- **Means:** The map's internal sign-in was reached from outside, whether or not it was let in.
- **Urgency:** Same day.
- **Do nothing if:** the owner allowed that run.
- **First step:** was a run from a developer's or agent's machine allowed? If not, tell the owner.
- **Fixed when:** no new requests.
- **More:** [browser checks](../charts/minecraft-fwb/README.md#browser-checks)

### The FWB web map is issuing too many test sign-ins

`JdwillmsenMinecraftMapServiceExchangeRate`

- **You notice:** Nothing.
- **Means:** More test sign-ins were given in an hour than the checks need.
- **Urgency:** Same day.
- **First step:** read the callers. If they are not the checks' own, an agent raises
  `map.checks.secret.generation`.
- **Fixed when:** the hourly count is back to normal.
- **More:** [browser checks](../charts/minecraft-fwb/README.md#browser-checks)

## Crew lab

A test world. None of these affect FWB.

### The crew console cannot save its history, and a restart would lose it

`JdwillmsenCrewControlEventStoreDegraded`

- **You notice:** The crew console still looks normal.
- **Means:** Event history is only in memory for 10 minutes or more, and a console restart loses it.
- **Urgency:** Can wait until morning; do not restart the console.
- **First step:** check the database.

  ```bash
  kubectl -n database get pods -l cnpg.io/cluster=platform-postgresql-cluster-prd
  ```

- **Fixed when:** the alert resolves.

### Part of the crew event history is gone for good

`JdwillmsenCrewControlEventsLost`

- **You notice:** Gaps in the crew history.
- **Means:** Events were dropped in the last hour and cannot be recovered.
- **Urgency:** Can wait.
- **Do nothing if:** the database problem is over; it resolves by itself.
- **First step:** see if the database refused any.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/crew-control --since=1h | grep "event_"
  ```

- **Fixed when:** no loss for an hour.

### The crew console is not clearing out its old records

`JdwillmsenCrewControlPruneFailing`

- **You notice:** Nothing.
- **Means:** The daily cleanup of old records has failed for 2 hours, including a retry.
- **Urgency:** Can wait until morning.
- **First step:** read the error.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/crew-control --since=3h | grep "prune_failed"
  ```

- **Fixed when:** a later run succeeds and it resolves.

### The crew console is refusing the new bot list

`JdwillmsenCrewControlRegistryInvalid`

- **You notice:** Bot list changes do not take effect.
- **Means:** All or part of the new list was refused for 5 minutes. The old list stays in use.
- **Urgency:** Can wait until morning.
- **First step:** read why.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/crew-control --since=1h | grep "registry_invalid"
  ```

- **Fixed when:** the alert resolves; fixing the file needs no restart.
- **More:** [bot list rules](../charts/crew-lab/README.md#unit-registry)

### The crew console is turning bots away because it cannot read their history

`JdwillmsenCrewControlHistoryUnread`

- **You notice:** Bots cannot check in with the console.
- **Means:** The console has not read bot history for 5 minutes; the database is the likely cause.
- **Urgency:** Can wait until morning.
- **First step:** read the error.

  ```bash
  kubectl -n jdwillmsen-prd logs deploy/crew-control --since=1h | grep "lifecycle_waiting"
  ```

- **Fixed when:** the alert resolves.

### Most crew lab bots are offline

`JdwillmsenCrewUnitsOffline`

- **You notice:** Bots are missing from the lab.
- **Means:** More than half have been offline for 10 minutes. After a server restart, a new game version is a likely cause.
- **Urgency:** Can wait until morning.
- **First step:** list the bots.

  ```bash
  kubectl -n jdwillmsen-prd get pods -l app.kubernetes.io/component=crew
  ```

- **Fixed when:** bots are online in the console.
- **More:** [units](../charts/crew-lab/README.md#units)

### The crew lab server is close to running out of memory

`JdwillmsenCrewLabServerMemoryHigh`

- **You notice:** Nothing yet.
- **Means:** The lab server has used over 75% of its memory limit for 10 minutes. If it keeps rising it will be killed.
- **Urgency:** Can wait until morning.
- **First step:** check current use. Before any restart, ask: planned work, anybody playing?

  ```bash
  kubectl -n jdwillmsen-prd top pod jdwillmsen-crew-lab-prd-minecraft-bedrock-0
  ```

- **Fixed when:** it is under 75% and the alert resolves; if it keeps climbing, an agent turns the daily restart back on.

### The crew lab server restarted or ran out of memory

`JdwillmsenCrewLabServerRestarted`

- **You notice:** Bots and players dropped briefly.
- **Means:** The lab server stopped unexpectedly in the last 30 minutes.
- **Urgency:** Can wait until morning.
- **Do nothing if:** it came back and happened once.
- **First step:** read the reason (`OOMKilled` means out of memory). Before any restart, ask: planned work, anybody playing?

  ```bash
  kubectl -n jdwillmsen-prd describe pod jdwillmsen-crew-lab-prd-minecraft-bedrock-0 | grep -A5 "Last State"
  ```

- **Fixed when:** it resolves after 30 minutes; if memory was the cause, an agent turns the daily restart back on.

## The FWB server is gone

For when `get pod` answers `NotFound`.

1. Ask: Is planned work running (a restore or an update)? Is anybody playing? If work is running,
   wait for it.
2. Look:

   ```bash
   kubectl -n jdwillmsen-prd get statefulset jdwillmsen-minecraft-fwb-prd-minecraft-bedrock
   kubectl -n jdwillmsen-prd get events --field-selector involvedObject.name=jdwillmsen-minecraft-fwb-prd-minecraft-bedrock
   ```

   `0/0`: it was switched off on purpose. `0/1`: it should be there, and a `FailedCreate` event
   says why it is not.
3. Wait 10 minutes; the cluster keeps trying by itself. The recovery job checks every 5 minutes,
   but it only reports, and raises nothing when the server is gone.
4. Still gone: send both outputs to an agent. Do not delete, force or resize anything.
