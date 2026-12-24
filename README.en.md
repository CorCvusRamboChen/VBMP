# VBMP — VOID/BREAKER co-op mod

An unofficial co-op mod for **VOID/BREAKER** (Stubby Games / Playstack), for up to four players, written in Lua on top of [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS). Not affiliated with or endorsed by Stubby Games or Playstack. [中文说明](README.md)

## Install

1. Download the latest `VBMP-x.y.z.zip` from [Releases](../../releases/latest).
2. Close the game, extract the whole archive and run `install.bat` (it finds the game through Steam).
3. Start the game from Steam as usual. From then on the mod checks GitHub for updates at every start and installs them for the next start (SHA-256 checked; `autoupdate=0` in `VBMP.ini` turns it off).

Every player needs the same VBMP version and must be a Steam friend of the host.

## Play

- **Host**: main menu → **联机** (co-op) → **开房** (host); it continues your save and hosts as soon as you are in. Already in a level: Esc → **联机** → **开房**.
- **Friend**: main menu → **联机** → **加入好友** (join a friend) → **加入** next to the host.
- A teammate is down: stand next to them and hold E (gamepad X) for 3 seconds.
- **Invite**: after hosting, **联机** → **邀请好友** (invite friends). A friend who is in the main menu also sees that you are hosting and can join from there.
- **Marks and phrases**: tap the middle mouse button to mark what you are looking at, hold it to pick a quick phrase (gamepad: D-pad down, double tap / hold).
- **Give things**: **联机** → **给东西** next to a teammate gives them credits or mods from your backpack.

The friend plays in the host's current run with a copy of the host's run inventory (weapons, mods, backpack, credits); after that each inventory is separate. The friend's own save is never written during co-op: when they go back to the main menu they return to their own run, and out-of-run progress earned in co-op (Voidium, upgrades, unlocks, research, decryptors, schematics) is carried into their save. Saves are backed up automatically whenever a join really happens.

## What is synchronised

- **World**: the host's save (layout, regions, story), destructibles, chests, switches, levers, obelisks, story and dialogue, region progress, traversal terrain between regions, which mission each region has, level changes.
- **Combat**: enemies run on the host (health and count ×1.5 for two players, ×2 for three, ×2.5 for four), each player's damage and enemy bullets aimed at whoever the enemy targets, downed / revive (the teammate's body falls and lies on the ground; the downed player sees who is reviving them), time stop, enemy drops (everyone gets their own).
- **Missions**: strongholds, wave missions, mini-bosses, boss arenas, extraction missions (data cube, upload zone, success and failure), the boss health bar.
- **Teammates**: a body (the Ranger model with a glowing ice overlay, walking / running / falling / firing animations), their bullets, grenades and ability actors (copies that deal no damage, so nothing is counted twice).
- **Interface**: the co-op screen in the main menu and pause menu, teammate health, names and markers are built from the game's own widgets.
- **Connection**: Steam P2P through a small helper process; a client whose host stops answering keeps trying to reconnect for 90 seconds.

The full list of co-op issues and their state is in [docs/coop-issues.md](docs/coop-issues.md) (Chinese); a comparison with mature co-op mods is in [docs/review-2026-12.md](docs/review-2026-12.md).

## Troubleshooting

See [docs/troubleshooting.md](docs/troubleshooting.md). In short: everyone on the same version, host clicks **离开联机** then hosts again, and if it still fails click **联机 → 帮助与日志 → 打包日志** and send the zip from your desktop.

## Development

- `src/lua/VBMP/` — the co-op mod; `src/lua/VBMP/steam/` — Steam P2P helper, auto updater, log export
- `src/lua/VBTools/` — single-player tools (panel in the inventory)
- `docs/` — design, rules, issue list, status; `research/` — reverse-engineering notes
- `tools/` — deploy / self-test scripts; `tools/ci/` and `.github/workflows/check.yml` — CI (Lua syntax, luacheck, offline tests of the protocol, sessions and a full room, PowerShell syntax)
- The repository contains no game files, extracted assets or keys.
