# VBMP — VOID/BREAKER co-op mod

An unofficial two-player co-op mod for **VOID/BREAKER** (Stubby Games / Playstack), written in Lua on top of [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS). Not affiliated with or endorsed by Stubby Games or Playstack. [中文说明](README.md)

## Install

1. Download the latest `VBMP-x.y.z.zip` from [Releases](../../releases/latest).
2. Close the game, extract the whole archive and run `install.bat` (it finds the game through Steam).
3. Start the game from Steam as usual. From then on the mod checks GitHub for updates at every start and installs them for the next start (SHA-256 checked; `autoupdate=0` in `VBMP.ini` turns it off).

Both players need the same VBMP version and must be Steam friends.

## Play

- **Host**: in the main menu, the "VBMP 联机" panel → **继续并开房** (continue and host).
- **Friend**: in the same panel, under the list of friends who are hosting, click **加入** (join) next to the host.

The friend plays in the host's current run with a copy of the host's run inventory (weapons, mods, backpack, credits); after that each inventory is separate. The friend's own save is never written during co-op: when they go back to the main menu they return to their own run, and out-of-run progress earned in co-op (Voidium, upgrades, unlocks, research, decryptors, schematics) is carried into their save. Saves are backed up automatically whenever a join really happens.

## What is synchronised

- **World**: the host's save (layout, regions, story), destructibles, chests, switches, levers, obelisks, story and dialogue, region progress, traversal terrain between regions, level changes.
- **Combat**: enemies run on the host (health and count scaled ×1.5 for two players), each player's damage and enemy bullets aimed at whoever the enemy targets, downed / revive, time stop, enemy drops (everyone gets their own).
- **Missions**: strongholds, wave missions, mini-bosses, boss arenas, extraction missions (data cube, upload zone, success and failure), the boss health bar.
- **Teammates**: a body (the Ranger model with a glowing ice overlay, walking / running / falling / firing animations), their bullets, grenades and ability actors (copies that deal no damage, so nothing is counted twice).
- **Connection**: Steam P2P through a small helper process; a client whose host stops answering keeps trying to reconnect for 90 seconds.

The full list of co-op issues and their state is in [docs/coop-issues.md](docs/coop-issues.md) (Chinese); a comparison with mature co-op mods is in [docs/review-2026-12.md](docs/review-2026-12.md).

## Troubleshooting

See [docs/troubleshooting.md](docs/troubleshooting.md). In short: both players on the same version, host clicks **离开联机** then hosts again, and if it still fails click **打包日志** in the main-menu panel and send the zip from your desktop.

## Development

- `src/lua/VBMP/` — the co-op mod; `src/lua/VBMP/steam/` — Steam P2P helper, auto updater, log export
- `src/lua/VBTools/` — single-player tools (panel in the inventory)
- `docs/` — design, rules, issue list, status; `research/` — reverse-engineering notes
- `tools/` — deploy / self-test scripts; `tools/ci/` and `.github/workflows/check.yml` — CI (Lua syntax, luacheck, codec round trip, PowerShell syntax)
- The repository contains no game files, extracted assets or keys.
