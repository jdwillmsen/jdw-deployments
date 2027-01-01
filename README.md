# jdw-deployments

[![License](https://img.shields.io/badge/License-PolyForm%20NonCommercial%201.0-blue)](https://polyformproject.org/licenses/noncommercial/1.0.0/)

Deployment manifests for the `jdwillmsen` tenant of the jdwlabs Kubernetes
platform. A personal homelab, published to read rather than to depend on: no
support is offered and the layout changes to suit its one operator.

ArgoCD discovers work here through the tenant's `deploymentRepo.url`. The
`jdwillmsen-deployments` ApplicationSet reads every `argocd/*/config.yaml`,
and generates one Application per entry in its `apps` list.

## Layout

```
argocd/<env>/config.yaml   app list for that environment
charts/<name>/             the chart each app points at
```

An entry names the chart by `chartPath` within this repo, so charts are
self-contained here rather than referenced remotely.

`syncWave` is written onto the Application but does not make one Application
wait for another. An Application that starts too early is retried a few times,
then waits for a new revision or a manual sync.

## Charts

| Chart | What |
|---|---|
| `minecraft-fwb` | Minecraft Bedrock server, migrated off an unmanaged Proxmox VM |
| `crew-lab` | Offline Bedrock lab server and the `crew-01` to `crew-03` worker units that join it |
| `proving-grounds` | Separate NetherNet test server (signed-in joins, add-ons, later training bots) |

### NetherNet, and why this server is not on it

Bedrock 1.26.51 prints this at ERROR level on every RakNet start:

```
Your current connection type is not set to NetherNet. In this release,
NetherNet is the only supported transport type.
Players will not be able to connect to your game without NetherNet.
```

**Do not act on that message the way it reads.** On 2026-09-15 it was taken at
face value and production was moved to `transport=nethernet` during an outage.
The signaling listener came up, the port was reachable from the LAN and
answered HTTP, and a real client still could not join -- it reported trouble
establishing NetherNet services. Meanwhile the switch took the server agent and
both AFK bots offline, because they are RakNet clients and there is no
configuration where both transports work.

The server runs `transport=raknet` and players connect on **31132**, unchanged.

What was actually wrong that day was the version: clients auto-updated to
1.26.51 while the server was on 1.26.45, and a version-mismatched server
rejects them. Updating the server fixed that. The NetherNet move came after,
on the assumption that RakNet was dead -- an assumption never tested against a
real client, because the only clients that connected in that window were Go
library clients that implement RakNet themselves and are unaffected by what
retail clients do. See `docs/incidents/2026-09-15-fwb-version-check-nethernet.md`.

The chart keeps everything the attempt produced, switched off:

| Kept | State | Why it is still here |
|---|---|---|
| `nethernet-service.yaml` | rendered, unused | NetherNet is where Mojang is going; the nodePort and UDP-range mechanics were expensive to work out |
| `nethernet-probe.yaml` | `netherNet.probe.enabled: true` | A TCP connect against the signaling port. FWB runs NetherNet, so it is the check that players can reach the server; turn it off if the transport goes back to RakNet |
| `listener-watchdog.yaml` | `listenerWatchdog.enabled: true` | Restarts a NetherNet server whose signaling port is not listening after an in-place restart; see `docs/minecraft-nethernet-public-route.md`. `crew-lab`, `proving-grounds` and `fwb-seed` ship the same file |

What a second attempt needs, beyond what is here:

- `transport=nethernet` and `server-udp-ports` in `server.properties` on the
  world PVC -- the itzg image maps neither key, so the chart cannot set them.
  A copy of the NetherNet file is kept at `/data/server.properties.nethernet`
- A **verified client join** before anything else is changed, and before the
  bots are taken down for it
- Probes that do not assume a transport. Every one the vendored subchart
  renders is an `mc-monitor status-bedrock` RakNet ping, so a NetherNet server
  has to run with liveness and startup disabled, which is how this workload
  spent that evening with no health check at all
- A route for the agent and both AFK bots, which have no NetherNet client

### The AFK bot(s)

`minecraft-fwb` also carries one or more optional headless clients (crew in
idle mode), off by default. Each holds a player slot so mob farms tick, and mirrors in-game chat
to its stdout as JSON — the server itself never logs chat, and no
`server.properties` setting makes it.

Two independent instances exist today, `bot` and `bot2` — separate
Deployment, PVC, and `MC_USERNAME` token-cache key each, so a second (or
third — copy the pattern) bot never collides with the first. They are kept as
separate named blocks + templates rather than a generic list on purpose: a
list would rename `bot`'s currently-unsuffixed resources and orphan its
already-authenticated token cache the moment the chart changed shape.

Enabling one is a two-step bootstrap, because it signs in as a real Microsoft
account:

1. Publish the image tag named in `bot.crew.image.tag` (or
   `bot2.crew.image.tag`).
2. Set `bot.enabled: true` (or `bot2.enabled: true`), then read the pod log
   for the device code and complete that login once — in a private/incognito
   browser window, or signed out of any account you don't want to
   accidentally authenticate instead. The token caches to a volume, so
   restarts are unattended afterwards.

   Watch for the plain line `Authenticate at https://www.microsoft.com/link
   using the code XXXXXXXX.`

The bot's XUID then goes on the server allowlist. It appears in the server log
on first connect.

**A device code can land on the wrong account.** The device-code page just
authenticates whatever Microsoft account is already active in the browser
that opens it — it does not prompt you to choose. If the wrong account ends
up signed in (confirm by checking which gamertag connects in the server log,
not by trusting what you intended to type): the cache has to be cleared and
the login redone.

Clearing it goes through git, by PRing `bot.enabled: false` (or
`bot2.enabled: false`), letting ArgoCD sync, then setting it back to `true`.
`enabled` gates the PVC as well as the Deployment and the Application prunes,
so the cache goes with it — which is the one situation where wiping it is the
point rather than an accident.

Then repeat step 2 above, this time actually in a fresh incognito window.

Do **not** reach for `kubectl exec ... rm -rf /data/auth/*`. The bot's
image is distroless and has no shell, so that fails with
`exec: "sh": executable file not found in $PATH` — and reading a token cache
out of a running pod is not something to reach for either.

#### Relocating a bot

The bot has no movement logic of its own — it just stands wherever it last
was. To move it, someone has to drive that account's client by hand, which
means taking the bot's own connection down first (only one active session per
account) and bringing it back after:

1. **PR** `bot.replicas: 0` (or `bot2.replicas: 0`) into this chart's
   `values.yaml`, merge, and let ArgoCD sync. Do **not** `kubectl scale`
   directly — this Application syncs with `selfHeal: true`, so a scale done
   outside git gets reverted on the next resync. `replicas` is deliberately
   the only thing gated here, not `enabled`: `enabled: false` would also
   delete the PVC and wipe the token cache, forcing another device-code
   login for no reason.

   Do not park the bot for this instead (see "Parking actors"): the agent
   kicks a parked actor's gamertag from the server, and that would be you.
2. Sign into that Microsoft account on your own device (phone, console, PC —
   same credentials as the device-code login) and move the character where
   you want it.
3. Log out on your device, then PR `bot.replicas` back out (or explicitly to
   `1`), merge, sync. The bot reconnects the same cached account and resumes
   exactly where you left the character — position is part of the world
   save, and the token cache was never touched.

A server restart alone does **not** need any of this: the bot reconnects on
its own (`RECONNECT_MIN_MS`/`RECONNECT_MAX_MS`), no manual step required.

### The server agent

`minecraft-fwb` also carries `minecraft-server-agent` (a chat-reading,
tool-calling assistant) and its sidecar `mc-console-bridge` (the only thing
with write access to the server console — a fixed command allowlist, no free
console access). Off by default, same `agent.enabled: false` pattern as the
bots above, for the same reason: it signs in as a real Microsoft account too.

#### Enabling the console bridge

The console-bridge half is gated by its own values file, `charts/minecraft-fwb/
values-console-bridge.yaml`, which the ArgoCD Application does not list. Until
it is listed, the chart renders the sidecar, the Service and the server's
`WEBSOCKET_*` settings not at all.

That gate exists because of one line. `minecraft-bedrock.extraEnv` sets
`WEBSOCKET_PASSWORD` on the **game server container** from the same secret the
sidecar uses, and the vendored subchart renders `extraEnv` through plain
`toYaml`, never `tpl` — so nothing in it can be made conditional, and a secret
reference there binds the server's own startup to that secret existing. On
2026-09-06 it did not exist: the server would not start, the StatefulSet would
not replace a pod that had never gone Ready, and the world was offline for 40
hours (`docs/incidents/2026-09-06-fwb-console-bridge-secret.md`).

**Enabling this restarts the live server pod.** The extraEnv and
sidecarContainers changes go on the server's own StatefulSet, and Bedrock has
no live-reload for either — ArgoCD's `selfHeal: true` will roll the pod on
the next sync. Time the merge for low player activity, the same care any
`minecraft-bedrock` chart change already warrants (see the incidents in
`docs/incidents/`), and be aware of the open upstream crash-on-join defect
(`docs/incidents/2026-08-31-bedrock-crash-on-player-join.md`) before doing so.

Bootstrap, in order. Steps 1 and 2 are separated on purpose: the ExternalSecret
renders by default precisely so that Vault can be proven *before* anything
depends on it. Do not collapse them.

1. **Populate the Vault secret this needs.** Run this yourself, in your own
   terminal — not through an agent's shell, per this repo's credential-
   minting rule (`AGENTS.md`):
   ```bash
   vault kv put kv/minecraft-fwb \
     console_websocket_password=<generate a real value> \
     console_bridge_token=<generate a different real value>
   ```
   (`llm_api_key`, if that secret is ever populated, lives in this same `kv/
   minecraft-fwb` document — this adds two properties to it, not a new path.)
2. **Confirm the secret actually materialised**, and do not proceed on any
   weaker evidence than this command's output. A `kv put` you believe you ran
   is not evidence; neither is another ExternalSecret in the chart naming the
   same document, since `bot-llm-externalsecret.yaml` is gated off and has
   never rendered:
   ```bash
   kubectl -n jdwillmsen-prd get externalsecret minecraft-fwb-console-bridge
   ```
   It must read `SecretSynced` / `True`. `SecretSyncedError` means the document
   or a property is missing — fix that first; nothing is broken yet while
   nothing consumes it.
3. Add `values-console-bridge.yaml` to `valueFiles` for `minecraft-fwb-prd` in
   `argocd/prd/config.yaml`, after `values.yaml` and `values-prd.yaml` (order
   matters — it merges over both). The server pod restarts (see above);
   confirm it comes back healthy (`tools/mc status`) before continuing. If it
   does not, remove that line again. A wedged pod may then need a person:
   see "Superseded revision" in `docs/minecraft-fwb-joinability-runbook.md`.
4. Publish the image tag named in `agent.image.tag`, then set
   `agent.enabled: true` and merge/sync.
5. Complete the agent's one-time Microsoft sign-in. As of agent 0.28.0 the
   code is a plain log line, not a `device_code_required` event, and there is
   no auth volume to clear (the token is a row in Postgres): follow
   [docs/minecraft-fwb-agent-reauth-runbook.md](docs/minecraft-fwb-agent-reauth-runbook.md),
   which also covers **a device code landing on the wrong account** and a
   sign-in Microsoft accepts and then rejects.
6. Add the agent's gamertag to the server allowlist — it cannot join without
   this, and the console-bridge only ever *reads* `allowlist.json`, never
   writes it:
   ```bash
   tools/mc whitelist add "<agent's gamertag>" --confirm
   ```

#### Why the console's origin check is off

Every start of the server logs a WARN saying the websocket origin check is
disabled and the server is open to Cross-Site WebSocket Hijacking. That is
deliberate, and it currently cannot be otherwise from this repo.

`mc-server-runner` admits a websocket only when the request's literal `Origin`
header appears in `WEBSOCKET_ALLOWED_ORIGINS`, and its flag parser drops blank
fields from that list — so the empty string cannot be an entry, and a client
that sends no `Origin` at all is refused under *every* allow-list, empty or
not. The console-bridge sidecar is exactly that client: it sends no `Origin`.
Turning the check on therefore answers the bridge with `403 origin not
allowed` and takes the console path down; it admits only clients that do send
an `Origin`, which means browsers, which is the threat. It was configured this
way round on first deploy and did exactly that.

What holds instead is the bind address: `WEBSOCKET_ADDRESS` puts the console on
`127.0.0.1`, no Service publishes that port, and no container declares it — so
the browser the attack needs has nothing it can reach. That pair is what
`tools/tests/test-console-origin.sh` pins, including that an allow-list is
never left set while the check is disabled, where it would read as protection
that is not applied.

Closing this properly needs the sidecar to send a fixed `Origin` of its own,
released as a new `mc-console-bridge` image; the chart can then name that value
in `WEBSOCKET_ALLOWED_ORIGINS` and drop `WEBSOCKET_DISABLE_ORIGIN_CHECK`. Until
that image exists, changing the setting here is an outage, not a hardening.

### Parking actors

The agent and both AFK bots are *actors*: accounts that put a player into the
world and keep the chunks around it loaded and ticking. Parking an actor
disconnects it, and that frees those chunks for Bedrock's global limits. It
does not move the actor. Lowering a bot's `viewDistance` does not do this,
because ticking follows the server's simulation distance around every player.

The actors are listed once, in `global.actors` in `values.yaml`. Each entry's
`defaultState` is the baseline git owns. A park is an *override* on top of
it, stored in Postgres with who set it, why, and usually when it expires. It
survives pod restarts, rollouts and leader handovers. Removing the override
always returns the actor to what git says.

Three ways in, all equivalent:

| From | Read | Park | Restore |
|---|---|---|---|
| In-game chat | `!presence` | `!park <target> [duration]` (operator) | `!unpark <target>` |
| `tools/mc` | `tools/mc presence` | `tools/mc presence park <target> --reason "<why>" [--for 2h]` | `tools/mc presence unpark <target>` |
| HTTP | `GET /v1/actors` | `PUT /v1/actors/{id}/presence`, `PUT /v1/groups/{group}/presence` | `DELETE /v1/actors/{id}/presence` |

`<target>` is an actor id (`agent`, `afk-bot-1`, `afk-bot-2`), a group
(`bots`) or `all`. Durations use Go syntax: `30m`, `2h`, `1h30m`.

```bash
tools/mc presence                                              # who is where, and why
tools/mc presence park bots --for 2h --reason "TPS recovery"  # both bots out for two hours
tools/mc presence unpark bots                                  # back to the git default now
```

There is no presence-only Service. `tools/mc presence` port-forwards to the
agent's existing `<release>-server-agent-metrics` Service on port 9090 — the
same one the bots poll — and authenticates with the `presence_token_tools_mc`
key of the `<release>-presence` Secret. It never prints the token.
`MC_PRESENCE_TOKEN` and `MC_PRESENCE_URL` override both, for use from outside
the cluster's kubeconfig. That Service already carries a parked leader and a
standby as ready; only a pod still starting is not, and answers `/v1` with a
plain 404 for up to 90 seconds — which is why parking the agent does not cost
the bots their endpoint.

**What to expect.** Bots poll every 10 seconds, and about 20 seconds after an
actor is parked the agent kicks its gamertag if the server still lists it,
because Bedrock holds a session open after the client leaves. So a parked
actor is gone from `tools/mc players` within about 30 seconds. After an unpark
or an expiry it is back once its next poll lands and its login completes,
usually within 30 seconds.

**Alerts follow presence now, so parking never pages.** Both
`JdwillmsenMinecraftAgentDisconnected` (critical) and
`JdwillmsenMinecraftAfkBotsDegraded` (warning, per actor) page only while
that actor's presence says it should be in the world; a parked actor's own
override stands down its alert, no silence needed. What still pages: the
agent when it should be present and its session is down, and a bot when it
should be present and has been out for most of thirty minutes — including a
died pod, which a silent bot's status ages out after a minute. A bot's
Deployment having no available replica also pages, but only while the agent
exports no presence series for it; `replicas: 0` in git never pages.

When `JdwillmsenMinecraftAgentDisconnected` fires with the agent pod running
but not ready and `auth_rejected` in its log, Microsoft has rejected the agent's
login. The runbook tells the causes apart and gives the next action for each:
[docs/minecraft-fwb-agent-reauth-runbook.md](docs/minecraft-fwb-agent-reauth-runbook.md).
`JdwillmsenMinecraftActorParkedLong` (new, warning) fires when an override
with no expiry has stood for over 24 hours — set `--for` on longer parks, or
`tools/mc presence unpark` before then. Changing the chart default does not
clear an existing override; unpark once the new default has synced.
**Fallback caveat:** while there are no presence series at all (the agent is
gone, presence is switched off, or its tables are not migrated yet), the
agent alert falls back to `mc_agent_connected` alone, which reads 0 for a
parked agent just as it does for a disconnected one — that fallback cannot
tell the two apart, so check `tools/mc presence ls` before chasing an
outage.

**Unpark clears the override unconditionally** — no version check, no
conflict, straight back to whatever `defaultState` says. There is no group
`DELETE` route, so unparking a group or `all` sends one `DELETE` per member;
a member already at its default is left alone, which makes a repeat of the
command a no-op rather than an error. If a later member's `DELETE` fails, the
output names what already came back before the failure, and the command
exits 1.

**Parking the agent.** It leaves the world but keeps monitoring: TPS, the
scheduler, the server watcher and the policy loop all keep running. What stops
is chat. While the agent is parked nobody can use `!` commands or `@server`,
including `!unpark`. A chat park of the agent (`@server leave`, or `!park all`)
therefore always carries a way back: one hour unless given a duration, and it
wakes when any player joins. A park from `tools/mc` or the API carries only
what you give it. Give `--for` when you park `agent` or `all`, or be ready to
`tools/mc presence unpark agent` yourself.

**If the agent is down,** the bots keep acting on the last answer they got,
and a bot that never got one uses its `defaultState`. An agent outage never
makes the bots flap. Expiries and wakes wait for an agent to hold the leader
lock again.

**Not for relocating a bot.** While an actor is parked the agent kicks its
gamertag from the server, which would kick *you* if you are signed in as that
account to move it. Relocation keeps its own procedure, "Relocating a bot"
above, through `replicas: 0`.

**Changing a default** (an actor that should normally be away) is a PR to
`defaultState` in `global.actors`. That restarts the actor's own pod and the
agent, but not the server.

**Adding a bot** means its values block and Deployment template (see "The AFK
bot(s)"), its key in `actors.botKeys` in `templates/_actors.tpl`, an entry in
`global.actors`, and a token. The render refuses an enabled bot with no actor
entry. The token is a new `presence_token_<id with - as _>` property in the
`kv/minecraft-fwb` Vault document, added the same way as the others (below).

**Tokens.** Three properties in `kv/minecraft-fwb`: `presence_token_afk_bot_1`,
`presence_token_afk_bot_2` and `presence_token_tools_mc`. The `<release>-presence`
ExternalSecret assembles them into the agent's `PRESENCE_TOKENS` and each
bot's own `PRESENCE_TOKEN`, so a bot's copy can never differ from the agent's.
Create or rotate them yourself, in your own terminal, never through an agent's
shell (`AGENTS.md`). Use `patch`, not `put`: `put` replaces the whole document,
and with it the console bridge's secrets.

```bash
vault kv patch kv/minecraft-fwb \
  presence_token_afk_bot_1="$(openssl rand -hex 32)" \
  presence_token_afk_bot_2="$(openssl rand -hex 32)" \
  presence_token_tools_mc="$(openssl rand -hex 32)"
kubectl -n jdwillmsen-prd annotate externalsecret jdwillmsen-minecraft-fwb-prd-presence \
  force-sync="$(date +%s)" --overwrite
kubectl -n jdwillmsen-prd get externalsecret jdwillmsen-minecraft-fwb-prd-presence   # SecretSynced / True
```

The tokens are hex because ESO substitutes them into a JSON string. After a
rotation, delete the agent and bot pods so they read the new values. Env from
a Secret is fixed at pod start. Use `kubectl delete pod`, not `kubectl rollout
restart`: selfHeal reverts the restart annotation.

**The switch** is `global.presence.enabled`, set in
`values-console-bridge.yaml` beside the bridge's own, so removing that file to
undo the bridge turns presence off with it. Off, the agent mounts no `/v1`
routes, the bots run exactly as they did before, and the bridge refuses every
`kick`. It needs bridge v0.4.0 or later, agent 0.22.0 or later and bot 1.2.0
or later. The agent and bot releases are the first to read the presence
variables. The bridge is v0.4.0 not for `BRIDGE_KICKABLE`, which v0.3.0
already reads, but for the `backfill` field it sets on events replayed from
log history, so that history the bridge replays on a reconnect is never
mistaken for a player joining and cannot wake a park. Turning it on or off restarts the server
pod once, because the bridge sidecar's kick list changes. The deploy-announce
hook counts that down like any other server restart.

### Reading the mob census

`census` runs daily at 05:40 UTC and prints a report of what lives in the world
and which 9x9-chunk regions have reached Bedrock's mob spawn cap — the
reproducible form of "why is nothing spawning near my base". That slot is not
arbitrary: it is clear of the backup, which starts at 04:00 and may run for an
hour, and of the version check, whose 05:00 run can be restarting the server
until 05:25. All three drive the same server's save protocol, and two of them
holding it at once produces a snapshot taken while the server was writing.

```bash
kubectl logs -n <namespace> job/$(kubectl get jobs -n <namespace> \
  -l job-name --sort-by=.metadata.creationTimestamp -o name | grep census | tail -1 | cut -d/ -f2)
```

Its first line says which world it read and when that world was captured. A
report reading `via archive` means the fresh snapshot could not be taken that
run — the server was down, or refused the save hold — and the numbers are up
to a day old. `via snapshot` means they are minutes old.

A line near the top reading `orphaned records N` counts saved actors that no
chunk lists. The game never loads them, so they are in none of the counts
below it; `mc_census_orphaned_records` carries the same number.

`census.enabled` is the switch. It shipped off, because the binary rides in the
agent image and a release carrying it had to be published first; it has been on
since agent 0.16.0, which is that release. `census.metrics.enabled` below
follows the same two-step and is on as of 0.17.0.

#### Removing mobs world-wide

`tools/mc cull` removes chosen mob types from the whole world, loaded chunks or
not. Nearly all of a long-lived world's mobs sit in chunks nobody has loaded,
where no console command reaches them.

```bash
tools/mc cull --types zombie,pillager --dry-run   # the plan: regions and counts
tools/mc cull --types zombie,pillager --confirm   # announce, kill, verify
```

Both take a fresh world snapshot through the census job in its listing mode
(`census -list`, agent 0.26.0 and later), which holds the server's save for a
few seconds exactly as the nightly census does. The dry run stops there: it
sends no kill, no ticking-area command and no chat. A real run announces in
chat, then for each group of targets force-loads its chunks with a ticking
area, kills by type inside that box, and unloads it again. It ends by taking a
second listing and exits non-zero if any target it planned to kill is still in
the save.

**Do not start a cull in the backup window.** Each listing holds the server's
save, and so do the backup, the nightly census, the version check and the
scheduled restart. With two holders, the first to finish resumes saving under
the other's copy, and nothing downstream can tell that archive is
inconsistent. The schedules keep the CronJobs apart; a cull runs whenever it
is started. So before each listing it looks for an active Job of one of those
four: the first listing refuses the run before anything is sent, and the
second waits for the job to finish, failing with the kills done but not
verified if it never does. The check cannot see a job that starts during the
listing's own two minutes, which is why the window still has to be avoided.

What it will not do:

- **Kill a name-tagged mob.** The kill is by type inside a box, so a group of
  targets with a name-tagged mob of a targeted type in its box, or within 64
  blocks of it, is skipped whole and reported under `skipped_targets`. This is
  decided from the snapshot: a mob name-tagged after it was taken, or one that
  walks more than 64 blocks into a box before that box's turn, is not
  protected.
- **Act on a stale listing.** If the snapshot could not be taken and the census
  fell back to last night's archive, the run is refused. The second listing is
  held to the same checks: one that is cut short or came from an archive fails
  the run, saying the kills were done but could not be verified.
- **Stop its own snapshot half way.** A run that is interrupted while its
  listing job is copying the world waits for that copy to finish before it
  removes the job, and leaves the job alone if it does not: the copy holds the
  server's save and resumes it on the way out.
- **Leave chunks force-loaded.** Every exit path removes its ticking areas and
  then asks the server which remain; one that will not unload fails the run
  and is named. Ctrl-C is one of those paths, and a second Ctrl-C is ignored
  while the areas unload.

Things the console does not tell you, each learned on the live server:

- `kill` reaches only ticking chunks, and a ticking area covering only the
  mob's own chunk is not enough: the box is padded by two chunks and given 20
  seconds to load (`MC_CULL_LOAD_WAIT`).
- A bare `@e[type=...]` ignores `execute in <dimension>` and matches every
  loaded dimension. Only volume arguments scope it.
- `tickingarea remove` is dimension-scoped and silent when the name is not
  there, so a remove sent from the console's own dimension does nothing to a
  nether area.
- A mob that is not persistent despawns as its chunk loads with no player
  near, and prints no `Killed` line. `killed_lines` is therefore a floor; the
  second listing is the result.
- The save lags the kills: a chunk is written out over the few seconds after
  its ticking area is removed, and a snapshot taken at once still lists the
  mobs that were just killed. The second listing waits 30 seconds first
  (`MC_CULL_SETTLE_WAIT`), and with players on that is not always enough, so
  a listing that still holds planned targets is taken again, up to three
  times (`MC_CULL_VERIFY_TRIES`). Only a target present in every one of them
  fails the run.
- `remaining` counts a target only if its saved position did not move, which
  is true of one that never ticked. A target in chunks a player keeps loaded
  can survive, walk and be saved elsewhere, and cannot then be told from a mob
  that spawned since. `in_kill_boxes_now` counts every mob of a planned type
  inside a planned box in the second listing, survivors and newcomers alike;
  it does not change the exit code, and a large number away from any base is
  the sign to run again.
- Drops land in chunks that unload seconds later. They stay until someone
  visits, which is why the announcement promises a five-minute despawn only
  near players.

Up to four ticking areas are held at once (`MC_CULL_BATCH`); the server allows
ten in total, and a run is refused if too few are free. Around 280 regions take
about three quarters of an hour.

#### The counts as metrics

The report is the better artefact for the spawn-cap and concentration tables,
and a bad one for "is world load growing?" — the Job log holding it is evicted
by `successfulJobsHistoryLimit` within three days. `census.metrics.enabled`
publishes the same counts as time series, without changing the report.

The path is three parts, because the census image is distroless and so has
neither a shell nor `kubectl`:

1. `/census -metrics-file /tmp/metrics.txt` writes a Prometheus payload at the
   end of a run that produced a report — and only then, so a world the census
   refused to report cannot put a fabricated dip on a graph
2. a `metrics-publish` sidecar in the same pod watches that file and writes it
   into the `<release>-census-metrics` ConfigMap. It is a native sidecar
   (`restartPolicy: Always` among the init containers), so it cannot hold the
   Job open, and it publishes once more on SIGTERM because the file lands
   moments before the census exits
3. `<release>-census-exporter` serves that ConfigMap, scraped by its own
   ServiceMonitor

A second exporter rather than a second payload in the backup exporter:
Prometheus drops an entire scrape on one malformed line, and the backup
freshness contract should not be able to lose to a census bug.

```bash
kubectl get configmap -n <namespace> <release>-census-metrics -o jsonpath='{.data.metrics\.txt}'
```

`mc_census_reported` is 0 until a census has published, which is what separates
"no run yet" from "a world with nothing in it".
`mc_census_world_taken_at_timestamp_seconds` and `mc_census_world_from_snapshot`
carry the provenance the report prints in words: a run that fell back to an
archive is reporting numbers up to a day old, and a graph cannot say so on its
own. The full metric list is in the agent repo's README.

### The world map

`<release>-map` (gameops `minecraft/mcmap`) serves a web map drawn from the
server's own save, so it shows what players built rather than what the seed
would generate. Every `map.refreshInterval` it asks the console bridge for a
snapshot (`POST /snapshot`, bridge 0.5.0 and later), which pauses saving for a
moment and streams only the files that changed, then re-renders the tiles
that changed. Its volume holds a mirror of the world, the tiles and the
renderer; all of it can be rebuilt, so it is not backed up.

It is published at `https://<map.host>` through the platform gateway, behind
a login, because the page shows where every base is. The page shows a
six-character code; the player types `!map <code>` in game chat; the agent
tells the map which XUID typed it, and that browser is logged in for a week.
Typing in chat is something only a player on the server can do. `!map logout`
ends every map login in that player's name, which is the way out for someone
who typed a code off another person's screen.

**Two ports.** `map.port` is what the route publishes: the page, the login,
and the map API and tiles behind a session. `map.internalPort` carries
metrics and the API the agent reports logins to, and must never be a route's
backend; `tools/tests/test-map.sh` fails if it becomes one, or if the map is
published with its login off. The tenant project may not create
NetworkPolicies, so that port is reachable from inside the cluster and its
token is what guards it.

**The token** the agent presents there is a login as any player. It is
generated in the cluster by `<release>-map-internal-token`, once, and read by
the map and the agent at startup. To rotate it, delete that Secret, wait for
it to be recreated, and restart both Deployments together. To log every
player out, delete `auth/session.key` on the map's volume and restart the
map.

**Quiet windows.** The backup and the census pause saving themselves, over
`kubectl exec`, where the bridge cannot see it. A map snapshot overlapping
one of them could resume saving under that job's copy, so `map.quietUTC`
keeps the map away from those times, and `tools/tests/test-map.sh` fails if
either job's schedule moves outside a window. Change a schedule and its
window together.

**The renderer** (uNmINeD) may be used but not redistributed, so it is not in
the image: the pod downloads it from unmined.net on first start, checks it
against the digest pinned in that release of the map, and keeps it on the
volume. A fresh volume after upstream has published a newer build fails that
check; the log names the digest it was served, and the fix is a map release
that moves the pin.

**Alerts.** `JdwillmsenMinecraftMapStale` and `...MapNeverRendered` say the
tiles have stopped updating; the page itself keeps serving what it has.
`JdwillmsenMinecraftSaveResumeOwed` is the one that matters for the world: it
means the bridge paused saving for a snapshot and the server has not
confirmed the resume for ten minutes. Run `save resume` from the console.
If the server is also not ready, it is most likely stuck half-stopped (a
`stop` that arrived during a hold, as on 2026-11-18) and no longer reads its
console: the hold-wedge watchdog kills its process after fifteen minutes not
ready, and the kubelet restarts it in place. Its job log says which condition
held it back if it did not.

**History.** With `map.history.enabled` the map (1.24.0 and later) also keeps
the tiles as they were on each day, on a second claim, `<release>-map-history`.
Unlike the volume above, none of that can be rebuilt, and a day that was
missed cannot be kept later: `JdwillmsenMinecraftMapHistoryMissed` is the
warning that a day has gone by without one, and
`...MapHistoryCaptureFailing` is the earlier word that today's capture is
failing. Nothing on the claim is ever deleted, so it only fills:
`...MapHistoryVolumeFilling` and `...MapHistoryVolumeFullSoon` warn while
there is still room, and `...MapHistoryVolumeNearlyFull` is critical. The
remedy for all three is to raise `map.history.persistence.size`; the claim
grows online. They watch the claim's own size, not the free space of the
storage pool behind it, which the cluster has no metrics for. Switching
history off stops the chart rendering that claim but leaves it and its days
on the cluster, because it is marked not to be pruned; removing it is a
deliberate `kubectl delete`. The settings, the alert thresholds, and what a
day costs, are under `map.history` in `values.yaml`.

To rebuild the map from nothing, scale `<release>-map` to zero, delete the
`<release>-map` claim, and let ArgoCD recreate both. Leave
`<release>-map-history` alone: it is the one claim of the map's that a rebuild
cannot give back. The first render at the pod's CPU limit takes several
minutes.

### The nightly restart, and the tick rate alert

`scheduledRestart` stops and restarts the server every day at **16:40 UTC**
(11:40 CDT). It exists because Bedrock 1.26.51.1 loses tick rate with process
age: 20.00 TPS after a restart, roughly 3.5 TPS/day lost after that, down to
12.5 by the second day. The same world on 1.26.45 held 20.00 flat across a
4.7-day process, and a restart puts it straight back — 12.8 to 19.98 TPS,
measured on 2026-09-18. The decay itself has no fix yet.

The slot is picked for where it leaves the decay. TPS holds near 20 for about
twelve hours of process age and falls after that, and players are online from
22:00 to 07:00 UTC with the peak at 02:00-03:00. 16:40 puts that peak at ten
hours of age, and had no players beyond the always-on bots in fourteen days of
session history. The slot also clears the other actors that drive this same
server: the backup starts at 04:00 and may hold the save until 05:00, the
census runs at 05:40, and the hourly version check can be restarting the
server until HH:25.

The restart is `send-command stop` through the server's own console — never
`kubectl rollout restart`, never a pod delete. The container comes back inside
the same pod on the same node with the world volume never unmounted; deleting
the pod is what migrated the volume and cost 11 `.ldb` files on 2026-08-30. The
job fails loudly if it sees a new pod UID afterwards rather than an incremented
restart count. Players online get a 120-second countdown first
(`scheduledRestart.leadSeconds`); an empty server is restarted immediately.

After each restart the job also records the network statistics the server
wrote for the process that just stopped. Bedrock writes them to
`/data/packet-statistics.txt` on every shutdown and overwrites the file each
time, and the backups copy only the world, so nothing else keeps them. They
come out as one JSON line, which makes a day's worth of processes comparable
in Loki:

```bash
logcli query '{namespace="<namespace>", container="scheduled-restart"} |= "packet_statistics" | json'
```

`seconds` is how long that process ran, and every count is a total over it.
Divide by `seconds` before comparing two nights.

`tickRateAlert` is the other half, and separately switchable. It fires when
`mc_agent_server_tps` sits under 17 for 30 minutes, paired with the agent's
freshness timestamp so a stale reading suppresses the alert instead of paging
about a frozen number. A second rule reports the measurement being gone at all,
since a comparison never matches a series nobody is producing. Replayed against
the 2026-09-16 decay the first rule would have fired at 20:15 that evening,
about thirteen hours in — the real thing went unnoticed for two days.

### Knowing whether players can actually join

Every check in this chart passed for the whole of the 2026-09-15 outage while
nobody could join. The RakNet ping answered, `mc-monitor` reported the server
online with players on it, and all three kubelet probes were green — the server
was a version behind its clients and refuses a mismatched protocol *before*
login, which is past everything being checked. The two clients that were
connected had joined before the fault and speak RakNet themselves, so their
presence argued the server was fine.

Two things now ask the question those checks could not.

**`joinProbe`** runs `/joinprobe` from the agent image as its own Deployment. It
performs the pre-login handshake once a minute against the in-cluster Service —
not the NodePort, which would also be testing HAProxy and the DNAT rules — and
publishes how far it got:

```bash
kubectl port-forward -n <namespace> deploy/<release>-join-probe 9103:9103 &
curl -s localhost:9103/metrics | grep mc_joinprobe
```

`port-forward` rather than `kubectl exec`: the agent image is distroless, so
there is no shell and no `wget` in that container to exec into.

`mc_joinprobe_joinable` is the one to read; `mc_joinprobe_stage` says where it
stopped (0 unreachable, 1 answered the ping, 2 refused the session) and
`mc_joinprobe_play_status` carries the server's own reason for a refusal, where
`2` is the version skew from September. `JdwillmsenMinecraftUnjoinable` fires
after ten minutes of that, which clears both an ordinary restart and the
nightly one with its countdown.

It needs no Microsoft account, because the protocol verdict arrives before any
credential is examined. What it cannot prove is that a real client can
authenticate and spawn.

When the alert fires — or when someone just says they cannot get in —
[docs/minecraft-fwb-joinability-runbook.md](docs/minecraft-fwb-joinability-runbook.md)
walks each stage the probe can report, and separates "server down" from "server
up but unjoinable", which look identical from a player's chair.

**`agent.sessionRecycleMs`** covers that half, at **six hours** — four proofs a
day. Each cycle is a real client authenticating and reaching spawn —
`mc_agent_session_established_timestamp_seconds` is when that last worked, and
`JdwillmsenMinecraftAgentSessionStale` fires if two and a half cycles pass
without one. Open player sessions are credited before the drop, the way a
leadership handover does, so nobody loses playtime to it.

The one thing worth knowing about it, because it was the open question before
this shipped at full cadence: this server holds a session open after a client
leaves (`playerIdleTimeout: 0`, and freeing an account has needed
`tools/mc run kick` before), so a rejoin by the same account could have been
refused as already connected. It is not — the first recycle dropped and was
spawned again 10.2 seconds later on the same account. A recycle that ever does
fail to come back raises `JdwillmsenMinecraftAgentSessionStale` after two and a
half cycles, and `sessionRecycleMs: 0` switches the whole thing off.

### Restoring a backup

The chart also carries a restore mechanism alongside the backup CronJob:
[docs/minecraft-fwb-restore-runbook.md](docs/minecraft-fwb-restore-runbook.md)
is the runbook, and covers what runs automatically (scaling the server down,
extracting onto a scratch PVC) versus what stays a manual, deliberate step
(promoting a verified restore onto the live world).

## Removing, renaming or moving an app

Argo CD deletes an application and its workloads when its entry leaves
`argocd/<env>/config.yaml`, the game servers included. So CI
(`validate-config`) fails unless the same change adds a line to
`argocd/removals.txt`:

```
remove <env>/<name>: <reason>   # entry removed or renamed, or the whole file deleted
move <env>/<name>: <reason>     # namespace or chartPath changed
```

Delete the chart folder in the same change if no other app uses it: another
check fails on a chart without an app. Only lines the change adds count, so
keep the old ones; rewording one adds nothing, and reverting a move needs a new
`move` line. Before you remove a game server, save its world: the volume may go
with the app.

If `main` holds a file that cannot be read, add `repair <path>: <reason>` with
the fix. It is then compared with its last readable version.

Two things it does not see: values files taken out of an entry, which can drop
parts of an app, and a pull request moved to another base branch without a new
push, which keeps its old result.

## Working on a chart

Dependencies are declared in `Chart.yaml`, pinned by `Chart.lock`, and the
resolved `charts/*/charts/` directory **is committed**. That differs from
`jdwlabs/deployments`, which gitignores it — those dependencies are `file://`
siblings already in the checkout, whereas these come from an external Helm
repository. Vendoring keeps ArgoCD's render path free of an upstream fetch
that would otherwise fail as a broken sync rather than a clear error.

After changing a dependency:

```bash
helm dependency update charts/<name>   # refreshes Chart.lock and charts/
helm lint charts/<name> -f charts/<name>/values.yaml
helm template <name> charts/<name> -f charts/<name>/values.yaml
```
