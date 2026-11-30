{{- define "backup.name" -}}
{{ .Release.Name }}-backup
{{- end -}}

{{- define "backupOffsite.name" -}}
{{ .Release.Name }}-backup-offsite
{{- end -}}

{{- define "backupOffsite.exporter.name" -}}
{{ .Release.Name }}-backup-offsite-exporter
{{- end -}}

{{- define "backupOffsite.metricsConfigMap" -}}
{{ .Release.Name }}-backup-offsite-metrics
{{- end -}}

{{- define "backupOffsite.scriptConfigMap" -}}
{{ .Release.Name }}-backup-offsite-script
{{- end -}}

{{- define "backup.exporter.name" -}}
{{ .Release.Name }}-backup-exporter
{{- end -}}

{{- define "backup.serverPod" -}}
{{ .Release.Name }}-minecraft-bedrock-0
{{- end -}}

{{- define "backup.metricsConfigMap" -}}
{{ .Release.Name }}-backup-metrics
{{- end -}}

{{/*
Created by an operator, never by this chart: ArgoCD would revert a managed copy
and the point is that a human's acknowledgement survives a sync.
*/}}
{{- define "backup.retentionAckConfigMap" -}}
{{ .Release.Name }}-backup-retention-ack
{{- end -}}

{{- define "backup.retentionScriptConfigMap" -}}
{{ .Release.Name }}-backup-retention
{{- end -}}

{{- define "backup.serverStatefulSet" -}}
{{ .Release.Name }}-minecraft-bedrock
{{- end -}}

{{- define "recovery.name" -}}
{{ .Release.Name }}-volume-recovery
{{- end -}}

{{- define "restore.name" -}}
{{ .Release.Name }}-restore
{{- end -}}

{{- define "restore.scratchPVC.name" -}}
{{ .Release.Name }}-restore-scratch
{{- end -}}

{{- define "bot.name" -}}
{{ .Release.Name }}-afk-bot
{{- end -}}

{{- define "bot2.name" -}}
{{ .Release.Name }}-afk-bot-2
{{- end -}}

{{- define "bot.serverHost" -}}
{{ .Release.Name }}-minecraft-bedrock.{{ .Release.Namespace }}.svc.cluster.local
{{- end -}}

{{/*
Where the bots, agent and join probe dial. NetherNet signaling is HTTP, and the
ICE candidates the server then offers carry the node address plus the pinned
UDP range, so clients must use the node address and nodePort that players use
rather than the cluster Service. The port is in the URL, which wins over
MC_PORT, so the two cannot disagree. A bare hostname selects RakNet.
*/}}
{{- define "bot.serverAddress" -}}
{{- if .Values.netherNet.enabled -}}
http://{{ .Values.netherNet.clientHost }}:{{ .Values.netherNet.signalingNodePort }}
{{- else -}}
{{ include "bot.serverHost" . }}
{{- end -}}
{{- end -}}

{{- define "bot.serverPort" -}}
{{- if .Values.netherNet.enabled -}}
{{ .Values.netherNet.signalingNodePort }}
{{- else -}}
{{ index .Values "minecraft-bedrock" "minecraftServer" "serverPort" }}
{{- end -}}
{{- end -}}

{{- define "netherNet.name" -}}
{{ .Release.Name }}-nethernet
{{- end -}}

{{- define "versionCheck.name" -}}
{{ .Release.Name }}-version-check
{{- end -}}

{{- define "versionCheck.candidatePod" -}}
{{ .Release.Name }}-version-check-candidate
{{- end -}}

{{- define "consoleBridge.name" -}}
{{ .Release.Name }}-console-bridge
{{- end -}}

{{- define "consoleBridge.host" -}}
{{ include "consoleBridge.name" . }}.{{ .Release.Namespace }}.svc.cluster.local
{{- end -}}

{{- define "agent.name" -}}
{{ .Release.Name }}-server-agent
{{- end -}}

{{- define "map.name" -}}
{{ .Release.Name }}-map
{{- end -}}

{{/*
The Secret holding the token the agent presents to the map's internal API,
and the key inside it. Defined once because the generator, the map and the
agent must all name the same thing.
*/}}
{{- define "map.token.name" -}}
{{ include "map.name" . }}-internal-token
{{- end -}}

{{- define "map.token.key" -}}
token
{{- end -}}

{{/*
The browser checks of the live map: the CronJob, its Secret and where its
evidence goes. Defined once because the generator, the map and the job must
all name the same things.
*/}}
{{- define "map.checks.name" -}}
{{ include "map.name" . }}-checks
{{- end -}}

{{/*
The Secret's name carries its generation. Raising map.checks.secret.generation
in git is how the secret is rotated: a Secret of a new name is generated, the
map and the job are pointed at it, and the old one is pruned with its
ExternalSecret. Nothing is deleted or restarted by hand.
*/}}
{{- define "map.checks.secret.name" -}}
{{- $g := .Values.map.checks.secret.generation | toString -}}
{{- if not (regexMatch "^[1-9][0-9]{0,5}$" $g) -}}{{ fail (printf "map.checks.secret.generation must be a whole number from 1, got %q" $g) }}{{- end -}}
{{ include "map.checks.name" . }}-secret-g{{ $g }}
{{- end -}}

{{- define "map.checks.secret.key" -}}
secret
{{- end -}}

{{- define "map.checks.evidence.name" -}}
{{ include "map.checks.name" . }}-evidence
{{- end -}}

{{/*
Whether the checks are wired up at all. One place, because five templates ask
and they must agree: a job with no secret, or a map told to accept a secret
nothing generates, is how a workload ends up waiting on something that never
arrives.
*/}}
{{- define "map.checks.on" -}}
{{- if and .Values.map.enabled .Values.global.consoleBridge.enabled .Values.map.checks.enabled -}}
{{- if not .Values.map.checks.secret.create -}}{{ fail "map.checks.enabled needs map.checks.secret.create: the map and the job both read a Secret that only the generator makes. Turn create on first, see the Secret Synced, then enable." }}{{- end -}}
{{- if not (regexMatch "^sha256:[0-9a-f]{64}$" (.Values.map.checks.image.digest | toString)) -}}{{ fail "map.checks.image.digest must be the sha256 digest of the minecraft-map-checks image: it holds a credential's worth of access to the map, and a tag can be moved" }}{{- end -}}
{{- if not (eq (.Values.map.checks.networkPolicyEnforced | toString) "true") -}}{{ fail "map.checks.enabled needs map.checks.networkPolicyEnforced: true, and that is only true once the platform enforces network policy in this namespace. The checks run a browser without its own sandbox, and their NetworkPolicy is the thing that keeps it to the map; in a namespace that is not enforced the policy renders and does nothing. See \"Browser checks\" in the chart README for what has to change in the platform first." }}{{- end -}}
{{- /* The map reads this as SERVICE_SESSION_TTL and refuses to start outside one to thirty minutes. A value it would refuse is refused here, at render, where it costs a failed check in CI and not a map that will not start. Whole minutes only, which is all anyone needs and all that can be judged without parsing a duration. */ -}}
{{- $ttl := .Values.map.checks.sessionTTL | toString -}}
{{- if not (regexMatch "^([1-9]|[12][0-9]|30)m$" $ttl) -}}{{ fail (printf "map.checks.sessionTTL must be whole minutes from 1m to 30m, which is what the map accepts; got %q. Anything else would stop the map starting." $ttl) }}{{- end -}}
{{- if and .Values.map.checks.evidence.enabled (not (eq (.Values.map.checks.evidence.acknowledgePrivateData | toString) "true")) -}}{{ fail "map.checks.evidence.enabled needs map.checks.evidence.acknowledgePrivateData: true. Evidence is screenshots of the live map, with players' real positions, gamertags and name tags in them, written to a volume in the cluster. See \"Evidence\" under \"Browser checks\" in the chart README for what lands on disk and who can read it, and set the value only having read it." }}{{- end -}}
true
{{- end -}}
{{- end -}}

{{/*
The image by digest, with the tag kept beside it where one is given: the
digest is what is pulled, the tag is what a person and Renovate read.
*/}}
{{- define "map.checks.image" -}}
{{ .Values.map.checks.image.repository }}{{ with .Values.map.checks.image.tag }}:{{ . }}{{ end }}@{{ .Values.map.checks.image.digest }}
{{- end -}}

{{/*
map.checks.alert.staleAfter as seconds, matched whole for the reason given
below for the live layer's.
*/}}
{{- define "map.checks.staleSeconds" -}}
{{- $v := .Values.map.checks.alert.staleAfter | toString -}}
{{- if not (regexMatch "^[1-9][0-9]*[hm]$" $v) -}}{{ fail (printf "map.checks.alert.staleAfter must be whole hours or minutes like 6h or 90m, got %q" $v) }}
{{- else if hasSuffix "h" $v -}}{{ mul (trimSuffix "h" $v | atoi) 3600 }}
{{- else -}}{{ mul (trimSuffix "m" $v | atoi) 60 }}
{{- end -}}
{{- end -}}

{{/*
map.alert.staleAfter as seconds. Written as a duration in values because that
is how the description reads; the expression needs a number.
*/}}
{{- define "map.staleSeconds" -}}
{{- $v := .Values.map.alert.staleAfter | toString -}}
{{- if hasSuffix "h" $v -}}{{ mul (trimSuffix "h" $v | atoi) 3600 }}
{{- else if hasSuffix "m" $v -}}{{ mul (trimSuffix "m" $v | atoi) 60 }}
{{- else -}}{{ fail (printf "map.alert.staleAfter must be whole hours or minutes like 2h or 90m, got %q" $v) }}
{{- end -}}
{{- end -}}

{{/*
map.live.alert.staleAfter as seconds, for the same reason as above.

The whole value is matched, not only its suffix. atoi answers 0 for anything
it cannot read, so 1.5h would render a limit of zero seconds, and the
staleness rule has no `for` behind it: it would fire on every evaluation.
*/}}
{{- define "map.liveStaleSeconds" -}}
{{- $v := .Values.map.live.alert.staleAfter | toString -}}
{{- if not (regexMatch "^[1-9][0-9]*[hm]$" $v) -}}{{ fail (printf "map.live.alert.staleAfter must be whole hours or minutes like 15m or 1h, got %q" $v) }}
{{- else if hasSuffix "h" $v -}}{{ mul (trimSuffix "h" $v | atoi) 3600 }}
{{- else -}}{{ mul (trimSuffix "m" $v | atoi) 60 }}
{{- end -}}
{{- end -}}

{{- define "deployAnnounce.name" -}}
{{ .Release.Name }}-deploy-announce
{{- end -}}

{{/*
A digest of the values that determine the server StatefulSet.

Used to tell a sync that will restart the server from one that only touches a
bot, a CronJob or the agent. It hashes the minecraft-bedrock subchart's values
rather than the rendered StatefulSet, because a parent chart cannot render its
own subchart to inspect the result.

That approximation is deliberate and has one known gap: bumping the vendored
subchart version changes the rendered pod template without changing these
values, so that one case would not warn. Every change made through this chart
does.

global.* is merged into the subchart's values, so global.actors and
global.presence would move this digest on every edit, though the StatefulSet
reads only the kick list derived from them: a bot's default flipped there
would count down a server restart that never comes. They are swapped for what
the bridge sidecar renders from them, and with presence off the digest is the
one it was before either existed.
*/}}
{{- define "deployAnnounce.serverSpecHash" -}}
{{- /* A copy, because set writes into the map it is given, and the original is the live subchart values every later template reads. */ -}}
{{- $values := deepCopy (index .Values "minecraft-bedrock") -}}
{{- $global := omit $values.global "actors" "presence" -}}
{{- if .Values.global.presence.enabled -}}
{{- $_ := set $global "bridgeKickable" (include "actors.kickable" .) -}}
{{- end -}}
{{- $_ := set $values "global" $global -}}
{{ $values | toYaml | sha256sum | trunc 16 }}
{{- end -}}

{{/*
A digest of the values that determine the chat agent's Deployment -- empty
whenever this sync leaves no agent in chat: the two flags that Deployment
renders under, and a replica count above zero, since the Deployment renders
at zero replicas but no bot is there to announce anything about.

Kept apart from the server's digest rather than folded into it, because the two
earn different announcements: a server restart disconnects everyone and is worth
holding the sync for, while an agent restart only takes the bot out of chat for
the length of a fresh login.

Empty rather than a real digest when no agent will be there, because turning the
agent off, or parking it at zero replicas to free its Microsoft account, moves
its values too. Both the recorded digest and the hook's comparison use this, so
an empty value on either side means "no agent was in chat", and neither losing
the bot nor getting it back is announced as an update -- telling players it
"will come straight back" about a sync that takes it away for good is the kind
of wrong warning this hook exists to stop sending.

Same approximation as the server's, for the same reason, with the same gap: a
change to the agent's template rather than to these values -- a probe, a
rollout strategy -- moves the pod without moving this digest, and that sync
stays quiet.

The actor list reaches the agent as PRESENCE_ACTORS, so it is part of what
restarts the agent once presence is on -- and nothing while it is off, which
keeps this digest unchanged until then.
*/}}
{{- define "deployAnnounce.agentSpecHash" -}}
{{- if and .Values.agent.enabled .Values.global.consoleBridge.enabled
          (gt (int .Values.agent.replicas) 0) -}}
{{- $values := .Values.agent -}}
{{- if .Values.global.presence.enabled -}}
{{- $values = dict "agent" .Values.agent "actors" (include "actors.json" .) -}}
{{- end -}}
{{ $values | toYaml | sha256sum | trunc 16 }}
{{- end -}}
{{- end -}}

{{/*
A digest of the values that determine the map Deployment's pod -- empty
whenever this sync leaves no map pod, for the same reason as the agent's: the
Deployment renders only with the map and the console bridge both on, and
neither losing the page nor getting it back is a restart worth announcing.

Kept apart from the server's digest because a map restart disconnects nobody.
It earns one line in chat and no countdown, and Renovate merges map image bumps
unattended, so this is the digest that moves most often.

Everything the map's pod template reads is in it, and nothing else. map.host,
map.persistence, the alert thresholds and the browser checks are left out because they reach the
HTTPRoute, the PVC and the alert rules, never the pod: a changed alert
threshold announced as a restart is the false warning this hook exists to stop
sending. The level name, bridge port, bridge secret name and the agent address
are in because the pod's env is built from them although they live outside
.Values.map.

Same approximation as the others, with the same gap: a change to the template
rather than to these values -- a probe, the strategy -- moves the pod without
moving this digest, and that sync stays quiet.
*/}}
{{- define "deployAnnounce.mapSpecHash" -}}
{{- if and .Values.map.enabled .Values.global.consoleBridge.enabled -}}
{{- /* A copy, because omit and set write into the map they are given, and the original is the live map values every later template reads. */ -}}
{{- $map := omit (deepCopy .Values.map) "host" "persistence" "alert" "checks" -}}
{{- $_ := set $map "live" (omit (get $map "live") "alert") -}}
{{- $inputs := dict "map" $map
      "levelName" (index .Values "minecraft-bedrock" "minecraftServer" "levelName")
      "bridgePort" .Values.consoleBridge.service.port
      "bridgeSecret" .Values.global.consoleBridge.secret.name
      "agentUrl" (and .Values.map.markers.waypoints .Values.agent.enabled (printf "%s:%v" (include "agent.name" .) .Values.agent.metrics.port)) -}}
{{- /* Of the browser checks' values only these reach the map's pod, and only once the checks are on: the Secret it is restarted onto and how long a session lasts. Their schedule, limits and alerts move the job and never the map. Absent while the checks are off, so that their being there to switch on changes no digest. */ -}}
{{- if include "map.checks.on" . -}}
{{- $_ := set $inputs "checks" (dict "secret" (include "map.checks.secret.name" .) "sessionTTL" .Values.map.checks.sessionTTL) -}}
{{- end -}}
{{ $inputs | toYaml | sha256sum | trunc 16 }}
{{- end -}}
{{- end -}}

{{- define "deployAnnounce.hashConfigMap" -}}
{{ .Release.Name }}-server-spec-hash
{{- end -}}

{{- define "agent.dbSecret.name" -}}
{{ .Release.Name }}-server-agent-db
{{- end -}}

{{- define "census.name" -}}
{{ .Release.Name }}-census
{{- end -}}

{{- define "joinProbe.name" -}}
{{ .Release.Name }}-join-probe
{{- end -}}

{{- define "census.metricsConfigMap" -}}
{{ .Release.Name }}-census-metrics
{{- end -}}

{{- define "census.exporter.name" -}}
{{ .Release.Name }}-census-exporter
{{- end -}}

{{- define "scheduledRestart.name" -}}
{{ .Release.Name }}-scheduled-restart
{{- end -}}

{{- define "tickRateAlert.name" -}}
{{ .Release.Name }}-tick-rate
{{- end -}}

{{- define "worldIntegrity.name" -}}
{{ .Release.Name }}-world-integrity
{{- end -}}

{{- define "worldIntegrity.lokiRules.name" -}}
{{ .Release.Name }}-world-integrity-loki-rules
{{- end -}}

{{- define "worldIntegrity.dashboard.name" -}}
{{ .Release.Name }}-world-integrity-dashboard
{{- end -}}

{{/*
The container the Bedrock server logs under, which is also its Loki `container`
stream label. The subchart names it after the release, and the cluster's log
pipeline carries no `pod` label, so this is the only way to select the server's
own output.
*/}}
{{- define "worldIntegrity.serverContainer" -}}
{{ .Release.Name }}-minecraft-bedrock
{{- end -}}

{{/*
worldIntegrity.censusStaleAfter as seconds, for the expression; values carries
it as a duration because that is how the description reads.
*/}}
{{- define "worldIntegrity.censusStaleSeconds" -}}
{{- $v := .Values.worldIntegrity.censusStaleAfter | toString -}}
{{- if hasSuffix "h" $v -}}{{ mul (trimSuffix "h" $v | atoi) 3600 }}
{{- else if hasSuffix "m" $v -}}{{ mul (trimSuffix "m" $v | atoi) 60 }}
{{- else -}}{{ fail (printf "worldIntegrity.censusStaleAfter must be whole hours or minutes like 2h or 90m, got %q" $v) }}
{{- end -}}
{{- end -}}

{{- define "skins.name" -}}
{{- printf "%s-skins" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
