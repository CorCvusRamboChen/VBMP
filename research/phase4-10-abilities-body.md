# Phase 4-10：队友的手雷 / 技能、队友身体、断线重连（0.13.0）

2026-12-16，build **26948067**（11-28 的游戏更新）。代码：
- `abilities.lua`（`ABILITY` 36）
- `puppets.lua`（身体）、`damagesync.lua`（复制品伤害清零）
- `session.lua`（重连）

## 游戏更新后的检查

新 build 上重新生成了 CXX 头文件（本地 `research/_local/dumps/26948067-20261216`），和 23764881 的转储比对：
- 我们代码里引用的 101 个类，字段和函数一个都没少；
- 房主模式下 53 个 hook 全部注册成功。

少掉的 335 个头文件只是这次转储时没加载，不是被游戏删掉：例如 `BP_Mission_MiniBoss`，VBMP 里仍然能 hook。

## 手雷和技能物体

- 都在 `/Game/ProjectLima/Blueprints/Mods/AbilityActors/BP_ABL_*`（资源清单）：
  - 有抛射运动的 7 种：ImpactGrenade、SwordGrenade、ThrowingKnife、ClusterScatter、MineFabricator、MissileStrike、EntropyBot_Projectile；
  - 放置型 2 种：BunnyHopMine、DeployableCover；
  - EntropyBot_Helper：生成后会跟着本地玩家飞，不复制。
- 注入 `IA_Grenade` 扔出 `BP_ABL_ImpactGrenade_C`：
  - `Activate`、`ReceiveBeginPlay` 的 hook 里已经能读到速度（2702, 0, 1054）；
  - Instigator 是本地角色，Owner 为空。
- 爆炸调用的是 `ApplyRadialDamageWithFalloff`（基础伤害 50）：
  - causer 是**本地角色**，instigator 是本地控制器；
  - 脚本生成的、没有 instigator 的复制品也一样，所以不能按 causer 区分复制品。
- 用脚本在同样的位置、以同样的速度生成同一个类，复制品会飞出去并在落点 `CauseExplosion`。
- 原生伤害函数的 hook 是在调用之前触发的，改参数会生效。
  - 规则：伤害点离某个复制品 700 以内（直接命中是 300 以内，而且复制品还在飞），就把伤害改成 0、不转发。
- `MissileStrike` 自己没有 `ReceiveBeginPlay`：反射列出来只有弹体停止事件和 `TryDestroyActor`。所以它靠每秒约 4 次扫描新实例来发现。
- 子物体（集束散射的小雷、造雷器放出的雷）不发：
  - 离复制品 400 以内的算复制品的，并按复制品处理；
  - 离我们自己发过的物体 400 以内的算我们自己的，对方的复制品会自己生成。

双开实测：两边各扔一颗，各"发 1、显示 1、清零 1"；客户端只转发了自己那颗（爆炸转发 1），房主收到 1。

## 队友身体

- 模型：游侠敌人 `SK_Ranger`（`/Game/ProjectLima/Meshes/Enemies/Ranger/`），装在 `SkeletalMeshActor` 上。
  - 朝向和脚底原点跟原来的人偶模型一样：yaw 要转 -90°，z 要减半身高。
- 动画：用 `PlayAnimation` 单独播 `AS_ENM_Ranger_*`，没有动画蓝图：
  - 待机、四个方向的走、八个方向的跑、上升 / 下落；开火时播 `Attack_Primary`。
  - 速度取自最近几个网络样本：40 以下待机，330 以下走，以上跑；竖直速度超过 300 算跳跃或下落。
- 外观：原样是黑色机器人带红灯，跟敌人一模一样；材质参数（各种 Emissive / Color / Tint 写法）一个都没对上。
  - `SetOverlayMaterial(M_IceOverlay2)` 把整个模型罩成发光的冰蓝白色，远处也一眼能认出来（截图 77–79、ice、exposure）。
- **坑 1**：`PlayAnimation` 在每帧的 `ReceiveTick` hook 里调用，客户端崩溃（从 Lua 调用里访问违例）。
  - 第一次调用会新建单节点动画实例。现在生成时就播待机，之后的切换都在网络循环里做。
- **坑 2**：动画资源对象缓存在 Lua 表里，客户端换关后就死锁了。
  - 原因：引擎回收了没有其他引用的资源，Lua 手里的对象成了悬空指针。现在每次都按路径重新查找。
- **坑 3**：`ipairs()` 遍历 `GetAllSocketNames()` 的返回值停不下来，游戏内存涨到 28 GB。
  - 原因：UE4SS 把引擎数组包装成对象。要用它自己的 `:ForEach`。
- 第一人称的手臂和枪：默认不画（化身还在，子弹从它的枪口出），`VBMP.ini teammate_arms=1` 打开。

## 断线重连

- 客户端发现房主超时（不是房主说了再见）：
  - 进入"重连中"，90 秒内每秒发 HELLO；
  - 收到 WELCOME 就恢复，不再重复备份 / 开启存档保护；
  - 超过 90 秒才结束联机。
- 重连后 15 秒内收到的世界存档：如果自己的关卡跟断线时房主的关卡相同，就不读，否则会被扔回存档位置。
- 双开实测：房主游戏线程空转 55 秒 → 客户端超时、进入重连 → 房主恢复后 10 秒内重连成功，没有重读世界。

## 持续集成

`.github/workflows/check.yml`，每次推送都跑：
- `luac5.4 -p` 检查全部 Lua 语法；
- `luacheck` 只查未定义的全局变量（111/113），能抓到 `abilities.lua` 里 `seen` 定义在使用之后那种错；
- `tools/ci/test_codec.lua`：14 种消息的编解码往返；
- 全部 PowerShell 脚本的语法解析。
