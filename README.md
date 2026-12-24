# VBMP — VOID/BREAKER 联机 mod

《VOID/BREAKER》（Stubby Games / Playstack）的非官方合作联机 mod（最多 4 人），基于 [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) 的 Lua 脚本。
An unofficial co-op mod (up to four players) for VOID/BREAKER, built on UE4SS Lua. Not affiliated with or endorsed by Stubby Games or Playstack. [English README](README.en.md)

## 安装

1. 从 [Releases](../../releases/latest) 下载最新的 `VBMP-x.y.z.zip`
2. 关掉游戏，把压缩包完整解压，双击 `install.bat`（自动找到 Steam 里的游戏）
3. 正常从 Steam 启动游戏。之后每次启动会自动检查新版本，下载后重启游戏生效

每个人都要安装同一个版本，并且和房主互为 Steam 好友。详细说明见压缩包里的 `README.txt`。

## 怎么玩

- 房主：主菜单 → **联机** → **开房**（进入自己的世界后自动开房）；已经在关卡里就按 Esc → **联机** → **开房**
- 朋友：主菜单 → **联机** → **加入好友**，点房主旁边的 **加入**
- 邀请：开房后点 **联机** → **邀请好友**；好友在主菜单时会看到你开房了，也可以直接加入
- 倒地的队友：走过去按住 E（手柄 X）3 秒救起
- 标记和短语：点一下鼠标中键标记你看着的地方，按住选一句快捷短语（手柄：十字键下，双击标记，按住选短语）
- 给队友东西：**联机** → 队友旁边的 **给东西**，可以给信用币和背包里的模组

朋友进入房主正在玩的那一局，复制一份房主这一局的武器、模组和背包，之后各自独立；离开后回到自己的存档，联机中得到的局外成长会带回去。

## 现在同步了什么

- **队友**：身体（游侠模型套冰蓝发光，有走、跑、跳、落、开火动画）、开火的子弹、手雷和技能（复制品，不重复造成伤害）
- **战斗**：敌人（房主计算，按人数加强，分别盯人，攻击动作同步）、子弹和伤害、倒地和救起（队友会倒在地上，自己的视角也会贴地，能看到谁在救你）、时停、敌人掉落（每人一份）
- **世界**：场景破坏、宝箱 / 开关 / 拉杆 / 方尖碑、剧情和对话、区域推进、区域之间的地形、每个区域是什么任务、换关
- **任务**：据点、刷波、小 boss、boss 竞技场和 boss 血条、撤离任务（插数据块、上传区、成功和失败）
- **界面**：主菜单和暂停菜单里的联机屏幕、队友血条、名字和标记，都用游戏自己的控件和画风
- **连接**：Steam P2P；房主没有回应时客户端自动重连 90 秒，重连或换关后自动补齐世界状态；连上后自动互换日志

出问题先看 [docs/troubleshooting.md](docs/troubleshooting.md)。完整的问题清单和状态见 [docs/coop-issues.md](docs/coop-issues.md)、[docs/status.md](docs/status.md)；和成熟联机 mod 的对照见 [docs/review-2026-12.md](docs/review-2026-12.md)。

## 开发

- `src/lua/VBMP/`：联机 mod；`src/lua/VBMP/steam/`：Steam P2P 辅助进程和自动更新
- `src/lua/VBTools/`：单机工具（背包里的面板）
- `docs/`：设计、规则、问题清单；`research/`：逆向调查记录
- 仓库里不包含任何游戏文件、解包资源或密钥
