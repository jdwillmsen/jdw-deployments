# Minecraft FWB — move the world off pve1

Moves the FWB server, and with it the world volume, from `talos-4h8-zy6` (a VM
on Proxmox host `pve1`) to `talos-lx0-6a4` (a VM on `pve5`). The chart change
is `minecraft-bedrock.affinity` in `charts/minecraft-fwb/values.yaml`. **R3:
this runbook runs only after the owner has approved the pull request by
name.**

Read [the 2026-08-30 incident](incidents/2026-08-30-fwb-world-data-loss.md)
first. A node move of this volume is exactly what lost world data that day, so
this procedure never lets Kubernetes do the move on its own.

## Why, and why only that node

`pve1` hard-rebooted on 2026-11-13, 2026-11-16 and 2026-11-22 (all Prometheus
keeps; the ticket counts six since 2026-11-06), and every VM on it rebooted
within about 40 s of the host. No other Proxmox host or Talos VM changed boot time in
that retention (the `vllm-inference` VM on pve5 booted on 2026-11-14 and
2026-11-27, both at 04:30:08, which looks scheduled; pve5 itself last booted
2026-09-23). Two reboots matched FWB chunk-loss events to the minute and the
2026-11-22 crash damaged the world. CPU thermal limiting on `pve1` is the
leading cause (`infrastructure/scenarios/pve1-cpu-thermal.md`).

| Worker | Proxmox host | Allocatable | Can take 8Gi limit / 4Gi request |
|---|---|---|---|
| `talos-4h8-zy6` | pve1 | 9.5 cpu, 20Gi | current home, unstable host |
| `talos-k3y-y3e` | pve2 | 3.5 cpu, 2.3Gi | no |
| `talos-2qd-v0u` | pve3 | 3.5 cpu, 2.3Gi | no |
| `talos-g1i-e3h` | pve4 | 3.5 cpu, 2.3Gi | no |
| `talos-lx0-6a4` | pve5 | 15.5 cpu, 61Gi | **yes, the only one** |

The control-plane nodes are tainted and have 4.7Gi. Measured 2026-11-30,
`talos-lx0-6a4` has 66% of its CPU and 31% of its memory requested, 105% and 75%
at limits. FWB adds 2 cpu / 4Gi requested, 4 cpu / 8Gi limit, so it lands at
about 80% CPU requested, 88% memory limit and 131% CPU limit. The node is
also at 108 of 110 pods (completed Job pods included), see P3. It already hosts the crew lab, the
proving grounds, the map and Prometheus. On 2026-08-30 this node was
CPU-saturated; it is not now (12% live).

`pve5` is also where `haproxy-1` (the Minecraft ingress and the API endpoint)
runs, so FWB and its ingress will share one host. That is one failure domain
instead of two, and `pve5` has its own history (the 2026-09-22 GPU wedge needed
a cold power cycle). Planned `pve5` work now takes FWB down with it; see
`infrastructure/scenarios/host-restart-coordination.md`.

## What stays the same for players

Players dial `mc.jdwlabs.com:19132`. The server advertises the WAN address in
`server.properties` (`server-udp-ports=<WAN>:19160-19179:31160-31179`), the
Services are NodePort with `externalTrafficPolicy: Cluster`, so a NodePort
answers on every node. Nothing a player types or any address on the world
volume changes. Two things name a node address and do change:

- Chart: `netherNet.clientHost` and `netherNet.probe.target` move from
  `192.168.1.87` to `192.168.1.163` (bots, agent, join probe, blackbox probe).
- Outside the chart: the DNAT rules in `/etc/minecraft-udp-nat.nft` on the
  HAProxy VM (`192.168.1.199`) point at a node address. Check which (window step 11).

## Before the window

None of these restarts the server.

P1. **Pick the window.** Lowest-population hour, announced in game and on
   Discord a day ahead. Avoid 03:55-06:15 UTC (backup, census) and
   16:30-16:50 UTC (scheduled restart). Budget 75 minutes. Expected player
   downtime is 10 minutes, planned maximum 20 (see the table at the end).
P2. **Rehearse the receiving side (recommended).** The risk is in the old node's
   unstage and the new node's `fsck`, so the useful rehearsal moves a test
   volume the same direction: from a pve1 node to `talos-lx0-6a4`. Put a
   throwaway StatefulSet with an iSCSI volume holding a copy of a test world
   (the proving grounds' archive) on `talos-4h8-zy6`, then scale it to 0,
   wait for the detach and let it start on `talos-lx0-6a4` while watching the
   receiving node's CSI log for `fsck`. A `recovering journal` line means the
   hazard is live. This is itself a live change and needs its own approval;
   skip it only knowingly.
P3. **Confirm the target.**
   ```bash
   N=jdwillmsen-prd
   R=jdwillmsen-minecraft-fwb-prd
   kubectl get node talos-lx0-6a4 -o wide        # Ready, 192.168.1.163
   kubectl describe node talos-lx0-6a4 | sed -n '/Allocated resources/,/Events/p'
   ```
   CPU requests must leave room for 2 cpu and memory requests for 4Gi. The node
   allows 110 pods and was at 108 on 2026-11-30 (completed Job pods count), and
   a `pve1` reboot pushes about 40 pods off `talos-4h8-zy6`. The FWB pod, its
   backup and its census Job all have to land here, so check there is room:
   ```bash
   kubectl get pods -A --field-selector spec.nodeName=talos-lx0-6a4 --no-headers \
     | grep -vE ' (Completed|Succeeded|Failed|Error) ' | wc -l      # keep under ~100
   ```
   Delete finished Job pods first if it is not.
P4. **Make sure the target can start every container without a registry.**
   The server pod runs `itzg/minecraft-bedrock-server`, `mc-console-bridge`,
   `alpine/k8s` (world guard and CronJobs) and `minecraft-map:1.39.0` (the
   `install-map-pack` init container). The itzg and `alpine/k8s` images are on
   `talos-lx0-6a4` already; the map there runs 1.53.0, not 1.39.0, and the
   console bridge may be absent. Pull both with throwaway pods pinned to the
   node. The bridge image has no `true`, so its pod can end `Failed` after the
   pull; read the pull from the events, not the phase:
   ```bash
   for img in ghcr.io/jdwillmsen/mc-console-bridge:0.9.1 ghcr.io/jdwillmsen/minecraft-map:1.39.0; do
     kubectl -n $N run prepull-$RANDOM --image=$img --restart=Never --labels=purpose=prepull \
       --overrides='{"spec":{"nodeName":"talos-lx0-6a4"}}'
   done
   sleep 90; kubectl -n $N get events --field-selector reason=Pulled | grep -E "bridge|minecraft-map"
   kubectl -n $N delete pod -l purpose=prepull
   ```
   Compare `kubectl -n $N get sts $R-minecraft-bedrock -o jsonpath='{..image}'`
   against the node's images for anything else; the node lists at most 50, so a
   miss there is a prompt to pull, not proof of absence.
P5. **Open the PR as ready for review only now** (it is a draft until here) and
   have it approved by the owner. Do not merge it. Merging changes the server's
   pod template, and ArgoCD would recreate the pod through `RollingUpdate` and
   migrate the volume the way it did on 2026-08-30. It is merged in window step 8,
   when the StatefulSet is already at 0.
P6. **TrueNAS snapshot readiness.** The world volume is zvol-backed on TrueNAS
   (`192.168.1.205`, IQN `iqn.2005-10.org.freenas.ctl:csi-pvc-d9b61e25-fbd7-4d7c-a400-e0324b6e2c8a-cluster`).
   Confirm the owner or an agent with TrueNAS access can take and delete a
   snapshot of that zvol during the window. The snapshot is taken after the old
   node has unstaged, so it holds whatever state the unstage left, including a
   dirty journal. It is for salvage and forensics and for damage done on the
   receiving side, **not** the primary rollback: that is the quiesced archive
   from window step 2.

## Window

Steps marked **[DOWNTIME]** are the ones players feel. Everything before step 4
leaves the server running.

### 1. Announce and clear players (server running)

```bash
tools/mc --world fwb announce "Server moves to a new host in 10 minutes and will be down about 10. Please log out somewhere safe."
```

Repeat at 5 and 1 minute. The owner rule stands: a restart with players on
needs an empty server or the owner's go-ahead. Park the AFK bots so they stop
writing to the world and do not rejoin into the gap:

```bash
tools/mc --world fwb presence park bots --for 2h --reason "FWB node move"
```

Do not run census listings or culls in the window; they hold the save.

### 2. Quiesced backup and chunk baseline (server running)

```bash
JOB=premove-$(date -u +%Y%m%dT%H%M%S)
kubectl -n $N create job --from=cronjob/$R-backup $JOB
kubectl -n $N wait --for=condition=complete job/$JOB --timeout=900s
kubectl -n $N logs job/$JOB | tail -20
```

The log must say `quiesced=1`. Record the archive name and its chunk count,
`ldb_files` and `ldb_bytes`:

```bash
P=/api/v1/namespaces/monitoring/services/platform-kube-prometheus-s-prometheus:9090/proxy/api/v1
for m in backup_archive_chunks backup_archive_ldb_files backup_archive_ldb_bytes; do
  kubectl get --raw "$P/query?query=$m" \
    | jq -r --arg m $m '.data.result|sort_by(.metric.archive)|.[-2:][]|$m+" "+.metric.archive+" "+.value[1]'
done
```

The newest values are the baseline (**BASE_CHUNKS**, **BASE_LDB_FILES**, **BASE_LDB_BYTES**; on 2026-11-30 it was 162902,
identical across the four nightly archives). `backup_archive_chunks` is the
map's own census count, up to an hour old when the job runs, not a count taken
from the archive; `ldb_files` and `ldb_bytes` are counted from the archive. Do
not start the stop sequence until `mcmap_world_census_last_success_timestamp_seconds`
is newer than the backup's start and `mcmap_world_chunks_lost` is 0, so the
baseline is the world as it is now. If the log says `quiesced=0`, or
the chunk count dropped against the previous archive, stop: do not move a world
that is already damaged; follow the [restore runbook](minecraft-fwb-restore-runbook.md).

### 3. Final state check before stopping (server running)

```bash
kubectl -n $N logs $R-minecraft-bedrock-0 -c world-guard --tail=1       # event clean
kubectl -n $N logs $R-minecraft-bedrock-0 -c $R-minecraft-bedrock --since=24h | grep -a -c "Trying repair"   # 0
tools/mc --world fwb players                                           # only the agent and bots
kubectl get volumeattachment | grep pvc-d9b61e25                       # one row, talos-4h8-zy6
```

### 4. **[DOWNTIME]** Stop the server without deleting the pod

```bash
kubectl -n $N scale statefulset $R-minecraft-bedrock --replicas=0
kubectl -n $N wait --for=delete pod/$R-minecraft-bedrock-0 --timeout=180s
```

This is the mechanism the restore runbook already uses. The container gets
SIGTERM and the image's runner sends `stop` on stdin (30 s grace), so the server
exits cleanly, as it did on 2026-08-30. **Never `kubectl delete pod` or
`rollout restart` here, and do not use the console `stop`**: that restarts the
container in place and does not release the volume. The chart renders no
`replicas` field, so ArgoCD's selfHeal leaves the 0 alone.

### 5. Wait for the volume to detach from the old node

```bash
for i in $(seq 36); do
  [ -z "$(kubectl get volumeattachment | grep pvc-d9b61e25)" ] && break; sleep 5
done
[ -z "$(kubectl get volumeattachment | grep pvc-d9b61e25)" ] || { echo "still attached"; false; }
sleep 60
```

No VolumeAttachment may remain. The extra minute is a margin against the
2026-08-30 failure, where unstage returned success with the ext4 journal still
dirty; it does not prove the journal is clean, which is why window steps 2 and 6 exist.
Check the old node's CSI log for an unstage error before going on:
`kubectl -n democratic-csi get pods -o wide | grep iscsi-node` to find the node
plugin on `talos-4h8-zy6`, then `kubectl -n democratic-csi logs <pod> -c csi-driver --since=10m`.

### 6. Snapshot the zvol (TrueNAS)

With the volume detached, take a TrueNAS snapshot of the zvol from P6, named
`fwb-premove-<date>`. It is not the primary rollback (see P6). Keep it until the
rollback window below has passed.

### 7. Check the target node's ingress and capacity

```bash
kubectl get node talos-lx0-6a4        # Ready
kubectl describe node talos-lx0-6a4 | grep -E "MemoryPressure|DiskPressure|PIDPressure"
```

### 8. Merge the PR, with the StatefulSet at 0

Owner-approved PR merges (rebase). ArgoCD syncs `jdwillmsen-minecraft-fwb-prd`.
The PreSync announce hook finds no server to talk to and skips (its error paths
exit 0). Confirm the new template and that nothing started:

```bash
kubectl -n argocd get app jdwillmsen-minecraft-fwb-prd -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
kubectl -n $N get sts $R-minecraft-bedrock -o jsonpath='{.spec.replicas} {.spec.template.spec.affinity}{"\n"}'
```

Expect `0` replicas and the affinity naming `talos-lx0-6a4` plus the `NotIn pve1`
term. The bots, agent and join probe restart onto `192.168.1.163` (harmless).
The backup, census and restore CronJobs now carry the same affinity.

### 8b. **[DOWNTIME]** Cold attach gate, still at 0 replicas

Force the attach and `fsck` on the new node before the server ever opens the
world, so a world damaged by the old node's unstage is found with no server
writing to it. **Trade-off for the owner:** the Job mounts the world read-write
(`backup-cronjob.yaml`), so this adds one stage and unstage on the receiving
node before the server's own stage. It is not a node migration, the Job writes
nothing to the world, and the alternative is to meet the first `fsck` with the
server starting right behind it; but it is one more unstage of a volume whose
unstage has been unreliable. Recommended; skip it only on the owner's say.

```bash
JOB=coldgate-$(date -u +%Y%m%dT%H%M%S)
kubectl -n $N create job --from=cronjob/$R-backup $JOB
kubectl -n $N wait --for=condition=complete job/$JOB --timeout=900s
kubectl -n $N get pod -l job-name=$JOB -o wide                    # must be talos-lx0-6a4
kubectl -n democratic-csi get pods -o wide | grep iscsi-node       # the plugin on talos-lx0-6a4
kubectl -n democratic-csi logs <that pod> -c csi-driver --since=15m | grep -a -i -E "fsck|recovering|journal"
for m in backup_archive_ldb_files backup_archive_ldb_bytes; do
  kubectl get --raw "$P/query?query=$m" | jq -r --arg m $m '.data.result|sort_by(.metric.archive)|.[-1:][]|$m+" "+.metric.archive+" "+.value[1]'
done
```

Go on only if the log shows **no** `recovering journal` or fsck exit 1, and
`ldb_files` / `ldb_bytes` equal **BASE_LDB_FILES** / **BASE_LDB_BYTES** (the
server was stopped, so they must match apart from the compactions the stop
wrote). A `recovering journal` line or a short count means the world is
already damaged: go to Rollback, restore from the window step 2 archive, and
do not start the server on it. The `volume-recovery` Job cannot interfere; it
exits when the pod is absent.

### 9. **[DOWNTIME]** Start the server on the new node

```bash
kubectl -n $N scale statefulset $R-minecraft-bedrock --replicas=1
kubectl -n $N get pod $R-minecraft-bedrock-0 -o wide -w     # Ctrl-C when Running
```

The pod must land on `talos-lx0-6a4`. If it is `Pending`, read
`kubectl describe pod` (affinity, resources) before touching anything. The CSI
node plugin on `talos-lx0-6a4` attaches, runs `fsck -f -p` and mounts. The gate in 8b is what stops a damaged world reaching the server; after this
step only the world guard (`enforce`) stands in the way, and it holds the pod in
`Init` if the LevelDB is visibly damaged. Take that hold as the signal to go to
Rollback.

### 10. Verify

```bash
kubectl -n $N logs $R-minecraft-bedrock-0 -c world-guard           # event clean, live_tables ~472, mode enforce
kubectl -n $N logs $R-minecraft-bedrock-0 -c $R-minecraft-bedrock | grep -a -E "Accepting clients|Server started|Trying repair|Corruption" | tail
tools/mc --world fwb players                                       # responds
```

Pass criteria, all of them:

1. `world-guard` says `clean`; no `would_hold`, no `held`.
2. The server log has **no** `LevelDB ... Trying repair` or `Corruption` line.
3. `Accepting clients on [::]:31132` (signaling) is present. A missing line is
   the 2026-10-31 failure; `listener-watchdog` restarts it after 6 minutes, but
   do not wait for it.
4. Take a second quiesced backup and compare:
   ```bash
   JOB=postmove-$(date -u +%Y%m%dT%H%M%S)
   kubectl -n $N create job --from=cronjob/$R-backup $JOB
   kubectl -n $N wait --for=condition=complete job/$JOB --timeout=900s
   ```
   Do not trust the chunk number until the map has re-counted: wait for
   `mcmap_world_census_last_success_timestamp_seconds` to be later than the
   scale-up and `mcmap_world_chunks_lost` to be 0 (the map re-counts every 5
   minutes), because `backup_archive_chunks` is the map's count, not one taken
   from the archive. Then `backup_archive_chunks` must be at least
   **BASE_CHUNKS** and `ldb_files` / `ldb_bytes` (counted from the archive)
   within what a few minutes of ticking changes of **BASE_LDB_FILES** /
   **BASE_LDB_BYTES**. Fewer chunks or files is a failure. The backup job must
   have scheduled on `talos-lx0-6a4`.
5. Listeners from outside the node: Prometheus
   `probe_success{instance="192.168.1.163:31134"} == 1` and the join probe's
   `mc_joinprobe_joinable` at 1 for 3 consecutive minutes.
6. One real client joins from the LAN and one over `mc.jdwlabs.com` if a
   remote player is available; the bots rejoin (unpark below).
7. `kubectl get volumeattachment | grep pvc-d9b61e25` shows `talos-lx0-6a4`
   only, and no `Running` or `Pending` pod of this release is on
   `talos-4h8-zy6` (finished Job pods stay listed there; ignore them).

Then unpark and announce:

```bash
tools/mc --world fwb presence unpark bots
tools/mc --world fwb announce "Move finished, thanks for waiting."
```

### 11. HAProxy DNAT target (no server restart)

On the HAProxy VM, read-only first:

```bash
ssh <user>@192.168.1.199 'sudo nft list table ip minecraft'
```

Read the file's opening lines first: if it does not flush or delete its own
table before defining it, `nft -f` adds rules and the old `192.168.1.87` ones
still match first. Also check whether a `table ip udpnat` exists (the infra
migration to it may have run), and edit whichever holds the FWB rules. If the
FWB rules (`19132 -> 31134`, `19160-19179 -> 31160-31179`) DNAT to
`192.168.1.87`, replace that address with `192.168.1.163`: back up
`/etc/minecraft-udp-nat.nft` with a dated copy, validate with `nft -c -f`, apply
with `nft -f`. The NodePort answers through any node, so FWB keeps working with
the old target as long as `pve1` stays up; leaving it means a `pve1` reboot cuts
off remote players of a healthy server. This file lives outside git; record the
change in the PR thread. The crew lab and proving grounds rules are separate
lines and are not touched.

### 12. After

Delete the TrueNAS snapshot once a nightly backup has run on the new node and
its chunk count is at least **BASE_CHUNKS** (04:00 UTC the next day) and no
`ArchiveChunksDropped` or `WorldGuardHeld` alert has fired. Leave the
pre-move archive in the retention set.

## Rollback

Decide by what has been written to the volume.

| State | Action |
|---|---|
| Failure before the server ran on the new node (pod Pending, image or scheduling problem the fix-in-place row cannot solve) | Make sure the StatefulSet is at 0 and the pod gone (`scale --replicas=0`; `volume-recovery` deletes a not-Ready pod on a stale revision every 5 minutes, so never revert under a live pod), wait for any VolumeAttachment to clear, then revert the PR (a one-commit revert: affinity back to `talos-4h8-zy6`). ArgoCD syncs it onto the 0-replica StatefulSet. `scale --replicas=1`. If no VolumeAttachment for `talos-lx0-6a4` was ever created the volume has not moved and this is a plain restart on the old node. If one was (the pod got as far as attach), going back is a second migration of the same volume with the same dirty-journal hazard; the window step 2 archive is the safety net. |
| Server will not start for a non-data reason (image pull, scheduling, ports) | Fix in place on the new node. Do not move the volume back for a pull or scheduling error. |
| World guard holds the pod, or the server logs `Trying repair`, or the chunk count is below **BASE_CHUNKS** | Scale to 0, wait for the VolumeAttachment to clear, then restore the world: the pre-move archive from window step 2, through [the restore runbook](minecraft-fwb-restore-runbook.md) (zero play lost, because the server was stopped from that backup onward; about 30 minutes). Do this on `talos-lx0-6a4`; do not shuttle the damaged volume back. The TrueNAS snapshot is for salvaging files from the damaged state, not for restoring: it carries the same dirty journal. |
| `talos-lx0-6a4` itself misbehaves after the move | The PR can be reverted to put FWB back on `pve1`, which is the host this move is escaping. Do not do that without the owner; an interim option is the restore runbook on `talos-lx0-6a4` after the node is repaired. |

## What restarts the server

| Step | Server | Players |
|---|---|---|
| Before the window, P1-P6 | running | unaffected |
| 1-3 | running | announced; asked to log out |
| 4 | **stopped** | **disconnected from here** |
| 5-8b | stopped | down |
| 9 | **starting** | down until `Accepting clients` and the join probe pass |
| 10 | running | back; one extra quiesced backup holds the save for a few seconds |
| 11 | running | not affected (new connections only) |

Downtime estimate, step 4 to the join probe passing: 30 s stop, 10-60 s detach,
the 8b gate's attach, `fsck` and copy (2-5 minutes, the largest addition),
30-60 s for the server's own attach and `fsck` (25 s on 2026-08-30), up to 60 s if the console-bridge
image has to be pulled, 60-90 s server start. **About 10 minutes expected, 20
planned maximum**, plus the restore time (about 30 minutes) if the world is
damaged. The whole window is about 70 minutes including the 10-minute notice.

## Risks

- **The volume migrates between nodes.** The cause of the 2026-08-30 loss was
  never established beyond a dirty journal after a successful unmount; the
  iSCSI path is the leading suspect. This runbook does not remove the hazard,
  it makes it survivable with a quiesced backup, a block snapshot, a guard that
  holds a damaged world and an explicit chunk-count check.
- **`talos-lx0-6a4` is near its 110-pod limit** (108 on 2026-11-30). When
  `pve1` reboots, about 40 pods leave `talos-4h8-zy6` and can fill the last
  slots, leaving the backup and census Jobs, or a restarted FWB pod, Pending.
- **`pve5` is a heavier failure domain** (see above): ingress and FWB on the
  same host.
- **CPU contention on `talos-lx0-6a4`.** The server pod is not a guaranteed
  QoS pod (requests 2 cpu / 4Gi, limits 4 cpu / 8Gi) and shares the node with
  the lab servers and Prometheus. Watch `tick-rate` alerts for a week.
- **Merging early.** Until step 8 the PR is a time bomb: any sync of it
  restarts and migrates the server. It stays a draft until the window.
- **`topology.jdwlabs.io/proxmox-host` does not exist yet.** The chart guard
  is inert until nodes carry it; the hostname pin is what holds. Follow-up in
  `jdwlabs/infrastructure`: add the label to each worker's Talos machine
  config (`machine.nodeLabels` on Talos 1.13, a `KubeNodeConfig` document on
  1.14), value the Proxmox host (`pve1`..`pve5`), applied per node with
  `talosctl apply-config --mode=no-reboot`, a human's command; the labels are
  reconciled onto the Node live. Add them before any other chart relies on the
  guard.
- **`fwb-seed` is still pinned to `talos-4h8-zy6`** (players' world, no
  backups). It is out of scope here and shares the same host risk.
