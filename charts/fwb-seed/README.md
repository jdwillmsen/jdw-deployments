# fwb-seed

A separate, minimal NetherNet Bedrock server whose world is generated from the
same seed as FWB. A fresh world: none of FWB's builds,
only its terrain. Same difficulty (hard), survival, no cheats, version 1.26.60.6.

| | |
|---|---|
| LAN join | `192.168.1.163:31301` |
| Public join | `mc.jdwlabs.com:19135` (needs VM nft + gateway rules, below) |
| Server / signaling / gameplay | 31300 / 31301 / 31310-31329 |
| Public TCP / UDP | 19135 -> 31301 / 19200-19219 -> 31310-31329 |
| Node | `talos-4h8-zy6` (lab node is at its pod limit) |
| Limits | 750m cpu, 1Gi (needs the 26Gi tenant quota) |

Public route (R3, by hand): add TCP 19135 and UDP 19200-19219 to the VM's
`/etc/minecraft-udp-nat.nft`, and a gateway Custom Service for UDP 19200-19219
(TCP 19135 is inside the existing 19132-19141 forward). See
`docs/minecraft-nethernet-public-route.md`.

No backups, by decision. This chart installs no packs.

## Private world settings

This repo is public, so the seed is not in it. It is property `level_seed` of the
`kv/minecraft-fwb-seed` document in Vault. `templates/world-settings-externalsecret.yaml`
copies it into the `fwb-seed-world-settings` Secret, and the kubelet expands it
into the server's `LEVEL_SEED`. It is FWB's seed too: never write it into a file,
PR, ticket or log.

Write or change it from your own terminal, never through an agent's shell, and
pass it on stdin (`level_seed=-`) so it is not on the command line. The server
reads it only when it creates a world, so an existing volume keeps the seed in
its `level.dat`.

Without the Secret the pod does not start. Check it before unpausing:
`kubectl -n jdwillmsen-prd get externalsecret fwb-seed-world-settings` must read
`SecretSynced`.
