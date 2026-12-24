# Phase 5.3：四人测试和新关卡的同步（2026-12-24，build 26948067）

四个游戏在同一台 gaming PC 上（A 房主、B 有画面，C、D 用 `-nullrhi` 无画面，每个约 1 GB 内存）。

## 查到的

- **新关卡的任务是每个世界各自随机抽的，没有种子**：第 6 区四个游戏抽到四套不同的任务。结果要等下一次 `MasterSave()` 才写进存档的 `ObjectSaveData`。我们在换关后 4 秒就发存档，发的是换关前的旧档（87 KB，正常约 200 KB）。
  修法（`worldsync.lua`）：等 `GM.HasGeneratedPlayerWorld?` 为真、角色的武器 / 背包 / 信用币都装好，再 `MasterSave()` 后发送。两次实测四边任务、商店一致；房主存档逐项对比，背包 / 武器 / 货币没有变化。宝箱仍各抽各的。
- **最终 boss 场地的 `RunProgressor` 半径只有 32**，走进去不会触发"带队友过来"。
- 房主不转发队员触发的 boss 开打，3–4 人时其他队员留在出生点。修法（`mission.lua`）：boss 的开始也转发。2026-12-25 重测通过：只有队员 C 走进去，四个人都进场开打。
- boss 场地的触发体（`OverlapMesh`，`SM_ArenaDome_Sphere`）是半径约 12700 的**球壳**，传送到里面不会触发，要从外面穿过去（测试时注意）。
- **敌人死亡走 `InitiateDeathEvent(Bypass?, FromMelee?)`**（内部调用 `FinalDeathEvent`）。`DeathEvent` 只播效果，敌人仍是 `Alive?` = true、站着。自爆的敌人 Bypass = true（不掉落）。修法（`enemies.lua`）：客户端改用它，`ENEMY_DEATH` 多带一个"不掉落"标记。
- 房主的尸体被移除后 `IsValid` 仍为真、位置在原点，要当作已移除，否则客户端的尸体多留最多 1 分钟。实测：现在约 10 秒后两边一起消失。
- 单发伤害 20 × 1、10 × 10 从房主和客户端打都精确计一次。最终 boss 上的总数比打出去的多（一次 60000 扣了 84000），原因没有查明，推测是游戏自己的加成。
- `VBMP_slots.txt` 同时读写会读到空文件，进程会重新领编号（只影响同机多开）。修法：`instance.lua` 记住自己的编号。
- `CharacterMovement.GravityScale` 平时是 2.65。

- **区域边界常常在断崖上空**（2026-12-25，第 6 区）：区域的触发球半径 9284（橙色区域 5400），相邻两块地之间有约 6500 的空隙，球的边缘正好落在空隙里。以前把其他人传送到"带头的人进入时的位置"，下面没有地面，悬停 25 秒才掉下去。现在等到有队友站在新区域的地面上，再传送到他身边（`regionsync.lua` 的 `landing`）；队友的人偶是流送源，那里的地面 1–2 秒就加载好，刚读完关卡时要 10–20 秒。

## 敌人状态和命中反馈（2026-12-25）

四人测试时发现客户端看到的敌人少了很多东西，2 人也一样，0.15.0 以前都有。

游戏的规则（游戏自己的教学文字）：带护盾的敌人对伤害免疫，近战才能打破护盾，打破后附近敌人失衡；有护甲的敌人不吃暴击、不会失衡，护甲怕投掷物、腐蚀和爆炸；失衡的敌人死亡时掉生命和弹药。

- **敌人属性**（`CH_AI_Base_C`）：`Tier` 等级、`ArmourType`（0 无、1 护甲、2 护盾）、`ShieldHealth/ShieldMaxHealth`、`ArmourHealth/ArmourMaxHealth`、`StaggerHealth/StaggerMaxHealth`、`IsStaggered?`，效果网格 `ShieldFX_Mesh`、`ArmourFXMesh`、`StaggerFX_Mesh`。
- 加效果用 `InitiateShield()` / `InitiateArmour()`；打破用 `BreakShield()`（带冲击波）/ `CrackArmour()`。
- **失衡**：入口 `StaggerEnemy()`，持续 8 秒。镜像敌人没有 AI 控制器，它会停在半路，所以在镜像上分别调用 `CrateStaggerFX()`（游戏里就是这个拼写）、`PlayStaggerAnim()`，结束时 `StopStaggerAnim()`、`RemoveStaggerFX()`，并自己写 `IsStaggered?`。
- **敌人身上的 `As CH Lima Character` 有两个用途**：它在追谁，以及它受伤时把命中反馈给谁、用谁的加成（`VAR_CriticalMultiplier`、`VAR_ElementalDamageMultiplier`、`VAR_ElementalDurationAddition`、`VAR_AlwaysApplyElemental?`）。`aggro.lua` 为了让敌人追队友，把它改成了替身，结果**房主打正在追队友的敌人时没有命中标记，也没有自己的加成**。为空时伤害是 0。
  修法（`enemies.lua`）：`ApplyPointDamage` / `ApplyDamage` / `ApplyRadialDamage(WithFalloff)` 的前置回调把它临时换成房主自己，后置回调还回去（可以嵌套，用栈）。原生函数的前后置回调都会触发，实测有效。
- 命中反馈的入口：`CH_LimaCharacter_C:HitenemyEvent(LastHit?, Headshot?, ArmourBreak?, FromMelee?)`、`PC_LimaPlayerController_C:CreateDamageNumber(位置, 数字, 暴击?, 抗性, 元素)`、`敌人:PlayDamageAudioEvent(...)`。
- **敌人死亡时有约 2% 掉武器模组**：`CH_AI_Enemy_C:SpawnDropLoot()`，由刷怪器安排，客户端的镜像从来不调用，所以客户端以前从普通敌人那里拿不到模组。
- **尸体**：镜像死后没有布娃娃，一直站着。`Mesh:SetCollisionProfileName(FName("Ragdoll"), true)` + `SetSimulatePhysics(true)` 就会倒下。
- **过场动画时控制器的 Pawn 是 `BP_CinematicCamera_C`**，它的 `LimaCharacter` 指向玩家。把镜头当成玩家写进敌人的 `As CH Lima Character`，游戏会直接崩溃（`Failed to find function EnemyReceivedDamage in BP_CinematicCamera_C`，2026-12-25 房主进 boss 过场时）。`aggro.localPlayer()` 现在只返回 `CH_LimaCharacter_C`。
- 刚被游戏的"脱困"代码挪过位置的敌人，短时间内伤害为 0（`UnstuckImmunity?`），不是同步问题。

新消息：`ENEMY_STATUS` 47、`HIT_RESULT` 48、`PLAYER_MODS` 49，`ENEMY_ANIM` 的操作 4（元素层数）。

还差的（已知，没有做）：
- 监听"敌人受到伤害"的少数模组（FireTether、HardThrow、ImpactLoader、IceBreaker、FreezeBurst 等）在客户端不触发
- 客户端不显示名字前面的"带有护盾"
- 房主也会看到队友打出的伤害数字；敌人被打中时的红色闪光不重放

## 通过的（四人，2026-12-24 和 12-25）

- 加入 46–67 秒；离开后重新加入 17 秒，其他三人不受影响；卡住的客户端自动重连
- 第 5 区 boss、最终 boss 各阶段、失衡和死亡，队员触发开打、队员打掉最后一击；boss 传送器换关；结尾段敌人同步
- 据点、刷波任务、撤离任务（包括"先上传完的人继续帮忙"）
- 护盾（3 个敌人四边一致，队员近战打破）、护甲（队员用投掷物伤害打破）、失衡（7 个敌人同时开始、同时恢复）、等级、元素
- 命中数字和标记：队员的子弹、近战、爆炸；房主打追队友的敌人
- 尸体在客户端倒下；14 个敌人死亡，武器模组的掉落判定房主和两个客户端各 14 次
- 三人倒地不算失败、救起、四人都倒地才失败；熵币照常先免死一次；失败后房主点"继续"，另外三人约 15 秒进入新的一局
- 短语轮盘；邀请页（真实好友列表，没有真的邀请）；"好友邀请你"弹窗（假数据）；用 `vbmp_join=` 启动后自动加入（用无效编号）；真实按键 G 扔手雷，另外三人都看到

## 还没测

- 真实 Steam 邀请从发出到加入；两台真实电脑上的 3–4 人；手柄；真实鼠标中键（目前用命令触发）
