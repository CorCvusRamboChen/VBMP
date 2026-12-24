# Phase 5.3：四人测试和新关卡的同步（2026-12-24，build 26948067）

四个游戏在同一台 gaming PC 上（A 房主、B 有画面，C、D 用 `-nullrhi` 无画面，每个约 1 GB 内存）。

## 查到的

- **新关卡的任务是每个世界各自随机抽的，没有种子**：第 6 区四个游戏抽到四套不同的任务。结果要等下一次 `MasterSave()` 才写进存档的 `ObjectSaveData`。我们在换关后 4 秒就发存档，发的是换关前的旧档（87 KB，正常约 200 KB）。
  修法（`worldsync.lua`）：等 `GM.HasGeneratedPlayerWorld?` 为真、角色的武器 / 背包 / 信用币都装好，再 `MasterSave()` 后发送。两次实测四边任务、商店一致；房主存档逐项对比，背包 / 武器 / 货币没有变化。宝箱仍各抽各的。
- **最终 boss 场地的 `RunProgressor` 半径只有 32**，走进去不会触发"带队友过来"。
- 房主不转发队员触发的 boss 开打，3–4 人时其他队员留在出生点。修法（`mission.lua`）：boss 的开始也转发。**修完还没重测。**
- **敌人死亡走 `InitiateDeathEvent(Bypass?, FromMelee?)`**（内部调用 `FinalDeathEvent`）。`DeathEvent` 只播效果，敌人仍是 `Alive?` = true、站着。自爆的敌人 Bypass = true（不掉落）。修法（`enemies.lua`）：客户端改用它，`ENEMY_DEATH` 多带一个"不掉落"标记。
- 房主的尸体被移除后 `IsValid` 仍为真、位置在原点，要当作已移除，否则客户端的尸体多留最多 1 分钟。实测：现在约 10 秒后两边一起消失。
- 单发伤害 20 × 1、10 × 10 从房主和客户端打都精确计一次。最终 boss 上的总数比打出去的多（一次 60000 扣了 84000），原因没有查明，推测是游戏自己的加成。
- `VBMP_slots.txt` 同时读写会读到空文件，进程会重新领编号（只影响同机多开）。修法：`instance.lua` 记住自己的编号。
- `CharacterMovement.GravityScale` 平时是 2.65。

## 通过的（四人）

加入 48–53 秒；第 5 区 boss、最终 boss 各阶段和死亡；坐 boss 传送器换关；最终 boss 后的结尾段敌人同步；据点 13 个敌人四边一致，清完四边都算完成。

## 还没测

- 上面 `mission.lua` 的转发；客户端尸体没有布娃娃，画面上是不是还站着
- 真实关卡里的撤离任务：gaming PC 上 `vbmp\save-slots\dual-1224-extract` 是第 6 区、(0,-82500) 有撤离任务的测试存档
- 短语轮盘的显示、邀请页和开房提醒、用 `vbmp_join=` 启动加入、四人倒地 / 救起 / 离开重进
- 真实鼠标中键、手柄、真实 Steam 邀请、两台真实电脑
