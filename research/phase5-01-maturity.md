# Phase 5-01：全面审查、敌人动作、客户端状态重同步（2026-12-24，build 26948067）

目标：把 0.13.0 的整个联机方案通读一遍，找出"平时能用、一旦掉线 / 换关 / 打 boss 就错"的地方并修掉。
下面分三部分：新查明的游戏事实、审查出的问题和修法、验证结果。

## 1. 新的游戏事实

### 1.1 用脚本进入真正的 boss 战

- 存档槽 `boss-before-fix` 载入 Biome_04，据点全部已完成。boss 场地是
  `BP_BossFightArena_Master_Boss_04_C`，在 (-294, -190497, 512)，离出生点约 10577。
- 一次传送进场地中心不会开战，小步穿过球壳才会（`OverlapMesh` 半径 6217，只认 Pawn 的重叠）。
  直接调用 `arena:MasterStartOutpost()` 也会：约 6 秒后出现有 AI 控制器的
  `CH_AI_BS_Boss_04_C`，血量先是 1800，开场动画过后变成 24258（所以开场时放大的血量会被覆盖）。
- 场上另有一个没有控制器、位置在原点、血量 1800 的 boss 对象，不是真的那个。
- 真正的 boss 血条 `WBP_BossHealthBar_C` 的 `IsInViewport()` 是 false，不能用它判断血条在不在。

### 1.2 boss 的阶段

- `CH_AI_Boss_C` 有 `Stage`、`NumberOfBossStages`（Boss 04 是 3）和 `ProgressBoss`、
  `RecoveredFromStun`、`SpawnBossStageLoot`、`FinalDeathEvent`（出处：`CH_AI_Boss.hpp`）。
- `Stage` 是**倒数**的：2 → 1 → 0。阶段结束时 boss 眩晕并刷一波小怪，小怪死光后 boss 满血进入下一阶段。
  真正死亡是 `Stage` 0、血量 ≤ 0、`Alive?` = false。
- 每个阶段结束时 `Health` 都会降到 0 以下（实测 -562），而 `Alive?` 仍然是 true、
  `CanTakeDamage?` 变成 false，播放 `AM_Boss04_Stagger_Start`。
  0.13.0 把"血量 ≤ 0"当成死亡，客户端会在第一阶段结束时看到 boss 死掉。

- 开场和结尾的过场动画各会往关卡和敌人池里放一个假 boss：在原点、没有控制器、
  `GetActorEnableCollision()` 为 false、血量 1800。
- 一场完整 boss 战里场地（`BP_BossFightArena_Master_C`，子类都没有重写这些函数）依次执行：
  - 进场：`MasterStartOutpost` → `StartStronghold` → `StartSequence`（玩家被放到 `PlayerStartLocation`）→
    约 8 秒后 `SequenceReady`、`StartShieldAnimation`
  - 每个阶段结束：boss 的 `InitiateDeathEvent` → `FinalDeathEvent` → `SpawnBossStageLoot`
  - 打赢：boss 的 `FinalDeathEvent` → 场地 `BossDefeated` → `StartDeathAnim`；2 秒后
    `AnimCompletedDeleteBoss` → `GiveRewards`；再 `OpenHatchAndSave` → `SaveBossProgress`
  - **场地从不调用 `StrongholdCompleted`，`Completed?` 一直是 false**（0.13.0 按这两个判断，所以客户端
    打完 boss 没有奖励，也没有出口）
- 出口下面是 `BP_BossTeleporter_C`，`InteractObjectHold()` 带到 `ZoneToTransferTo`（Boss 04 → 第 5 区）。

### 1.3 敌人的攻击和动作

- 所有敌人和 boss 的攻击都经过 `CH_AI_Base_C:PerformAttack(int32 AttackNumber)`
  （由 `BTTask_PerformAttack_C` 调用），再分到 `AttackZero` … `AttackNine`。
- 动作（蒙太奇）经过原生函数
  `/Script/AnimGraphRuntime.PlayMontageCallbackProxy:CreateProxyObjectForPlayMontage(mesh, montage, rate, startPos, section)`，
  可以 hook。实测看到 `AM_Boss04_AttackOne_Grenades`、`AM_Mutt_Attack_Primary_Start`、
  `AM_Hound_Evade_L`、`AM_Ignit_Attack_Primary`、`AM_Boss04_Stagger_Start`。
- 编号和函数名不是一一对应：`AttackFour` 播放的是 `AM_Boss04_AttackZero_Melee`，并触发
  `ProduceLeftLegShockwave` / `ProduceRightLegShockwave`。
- 在没有控制器的 boss 副本上调用 `PerformAttack(0)`，会照常生成 `BP_DamageField_C`
  （`ApplyRadialDamageWithFalloff(25, 5, …, 250, 450, 0, DamageType_Enemy_C)`，causer 是 boss）和
  `BP_EnemyShockwave_Master_C`（对本地玩家 `ApplyPointDamage` 25）。

### 1.4 队友身体

- Ranger 还有 `AS_ENM_Ranger_Stagger_Loop`（跪倒循环），用来表示倒地等救的队友
  （出处：资源清单）。

### 1.5 手雷 / 技能物体的伤害属性

`Base Damage` 只在 `BP_ABL_ImpactGrenade_C`、`BP_ABL_SwordGrenade_C`、`BP_ABL_ClusterScatter_C`
上有；飞刀、地雷制造机、导弹、熵机器人、兔子跳地雷、掩体都没有，伤害是蓝图里写死的。

- 原生函数 `/Script/Engine.GameplayStatics:FinishSpawningActor` 可以 hook，能看到游戏生成的每一个
  Actor，包括 UE4SS 的 `SpawnActor`。真手雷会生成 `BP_ABL_ImpactGrenade_C` 和手里的
  `BP_ABL_ImpactGrenade_Dummy_C`。
- 9 种都不会再生成别的技能物体。`MineFabricator`、`ClusterScatter` 名字像制造器，其实就是扔出去的地雷和集束弹。
- `BunnyHopMine`、`DeployableCover` 没有 `ProjectileMovement`。读不存在的属性再读 `.Velocity.X` 不会报错，
  得到的是 `TrivialObject` 占位对象，要用 `type(v) == "number"` 判断。
- 没用过的技能类会被卸载，`StaticFindObject` 找不到时要先 `LoadAsset`。

### 1.6 Steam 不可靠通道

`steam_probe.ps1`（appid 480，给自己发包）：可靠包 1 秒到，连上之后的不可靠包
（`k_EP2PSendUnreliableNoDelay`）也能到。

### 1.7 玩家的死亡规则

- 致命一击不管原来多少血，都只把血降到 0，并设 `CH_LimaCharacter_C["IsOneHit?"] = true`：
  游戏自带的"最后一口气"，人还能动。这时再挨一下，不管多少伤害都会死，而且**不经过**
  `DealDamageToPlayer`：`ReceivePointDamage` → `Save_PlayerDeath` → `Death_DropArms` → `WBP_DeathScreen_C`。
- `VAR_HasEntropyToken?` 为真时，这一下消耗掉复活币，回到 70 血。回血会清掉 `IsOneHit?`。
- 上一次受伤后约 1 秒内的伤害无效。
- `DealDamageToPlayer` 的 hook 回调里读到的已经是扣过的血量。
- 死亡界面的"继续"会重新载入**同名**关卡（新的一局），只比较关卡名会以为什么都没发生。

### 1.8 其他

- 换关后，旧世界的 Actor 有一段时间 `IsValid` 仍为真，但它的组件函数返回 `TrivialObject`。
- 死掉或 `K2_DestroyActor` 过的敌人在垃圾回收前仍会被 `FindAllOf` 找到，血量是旧的；
  对它们调用函数什么都不执行，位置返回 (0,0,0)，`IsActorBeingDestroyed()` 有时也返回 false。自爆的 `CH_AI_Tick_C` 是 `Alive?` = false 而血量大于 0。
- 可破坏物：一块墙破了会对整块的邻居也调用 `BatchDestroyEvent`（`Swapped?` false、血量 500）；
  有的物体名字里的类和真实的类不一样（名字 `BP_DST_DBK_Wall_Tile_A_C_UAID_…`，类
  `BP_DST_DBK_Wall_End_A_C`）；破掉的物体失去根组件，位置变成 (0,0,0)。
- 汽车车门是 `Door_L_GEN_VARIABLE_…_CAT_0` 这样的子物体，同款车的名字都一样，要配合位置识别；
  掉下来后改名 `DESTROYED_…_CHILDACTOR_n`，两边不同。
- **两种 `pcall` 拦不住的崩溃**（2026-12-24，从崩溃报告的调用栈反汇编得出，UE4SS `v3.0.1-1196`）：
  - 对空对象调用 `GetClass()` / `GetFName()` / `GetFullName()`：UE4SS 直接读空指针（地址 `0x10` 是类、
    `0x18` 是名字）。属性和蓝图函数没这个问题，只会得到 `TrivialObject`。空对象的来源：hook 参数
    （`FinishSpawningActor` 在生成失败时传空）、空的对象属性、换关瞬间的 `GetWorld()`。
  - 用还在后台加载的蓝图类 `World:SpawnActor`：`StaticFindObject` 已经能找到这个类，但它的函数还没绑定，
    引擎调到空指针（`rip = 0`）。加载状态看 `obj:HasAnyFlags(0x3400)`（`RF_NeedLoad`、`RF_NeedPostLoad`、
    `RF_NeedPostLoadSubobjects`），类要连函数和父类一起看（`loading.lua`）。
    实测：战斗中途加入 6 次，有 3 次碰到（`CH_AI_Grunt_C` 标记 `0x3000`，持续 1–14 秒）；对它调用
    `LoadAsset(类路径)` 2–5 毫秒就加载完。
- 一个只剩一方认识的连接：房主踢掉超时的客户端以后，仍会回应它的 `PING`，客户端因此永远不知道自己掉线了。

## 2. 审查出的问题和修法

编号和说明见 `docs/coop-issues.md` 第 17 条起。

## 3. 验证结果

环境：gaming PC 上同时开两个游戏（本机文件通道，不是 Steam），build 26948067，存档 `dual-1224-b`（Biome_04，
boss 场地前）。离线：编解码 17/17、会话 32/32、传输 9/9。

| 项目 | 结果 |
|---|---|
| 加入、传存档、世界状态补发 | ✅ 37–56 秒（含启动两个游戏） |
| 加入时复制房主当前的背包 | ✅ 房主捡 777 币后 B 加入，两边都是 1208（修之前 B 是 431） |
| 场景破坏双向 5 + 5 块、汽车车门 | ✅ 两边一致 |
| 最后一口气 → 倒地 → 倒地后连挨三下 → 队友救起 | ✅ 不死，救起后速度和血量恢复 |
| 熵复活币 | ✅ 先消耗它，回到 70 血，不倒地 |
| 全队倒地 → 两边都死 → 房主"继续" → 客户端自动进入新的一局 | ✅ 互相能看见 |
| 客户端先走进 boss 场地 | ✅ 房主同时开打，两边都有过场 |
| boss 三个阶段（客户端打，最后一版代码又打了一遍） | ✅ 血条、阶段、眩晕、小怪、每阶段掉落 |
| boss 最后死亡 → 奖励 → 出口 | ✅ 两边同时，客户端也有 |
| 房主坐 boss 传送器去第 5 区 | ✅ 客户端 7 秒内自动跟到 |
| 打到一半的 boss 战里加入 | ✅ 直接被带进场地，boss 和小怪都在，血量和房主一致；带防护的两版各连续离开再加入 6 次，不崩 |
| 9 种技能物体，双向 | ✅ 9/9（最初只有 4/9，后来 7/9） |
| 客户端卡死 48 秒 | ✅ 房主踢掉后，恢复的同一秒重新加入，不重读世界，破坏状态补发 |
| 游戏版本互报 | ✅（测试机上 mod 版本为空，因为 `version.txt` 被测试改名） |

没有测到的：两台真实电脑、两个 Steam 账号之间的不可靠通道；真实关卡里的撤离任务；有玻璃的关卡
（玻璃现在只靠 `DestroyGlassManual`）；Boss 04 以外的 boss；真实按键 E 救人（用测试命令代替）。

测试里踩的坑：游戏里的慢动作会拉长 Lua 计时器；读刚销毁的模型的网格资源让客户端卡死（测试脚本的问题）；
`Debug_GodMode` 会和倒地模块互相干扰，保护玩家要用 `bCanBeDamaged = false`。
