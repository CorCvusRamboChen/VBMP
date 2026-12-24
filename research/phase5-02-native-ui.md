# Phase 5-02：用游戏自己的菜单和控件做联机界面，以及倒地动画

- 日期：2026-12-24，build `26948067`
- 起因：用户要求"我还要做游戏内的ui，不要外置ui"，并问倒地动画有没有
- 方法：双开测试里用 VBDev 直接执行 Lua、截图核对；字段名出自 `research/_local/dumps/26948067-20261216/CXXHeaderDump`，主菜单的控件不在转储里（转储是在关卡里取的），是在运行中的菜单里读到的
- 代码：`src/lua/VBMP/Scripts/gameui.lua`（通用零件）、`menu.lua`（联机屏幕）、`hud.lua`、`downed.lua`、`puppets.lua`、`mark.lua`

## 1. 一整块游戏自己的屏幕

- 根控件：`/Script/VOIDBREAKER.Default__PL_GameStatics` 的 `GetRootWidget(PlayerController)`，返回 `VB_RootPlayerWidget_C`（字段 `MenuStack`、`ModalStack`、`FullScreenStack`；`PushWidgetToMenuStack(类)`、`PushInstancedWidgetToMenuStack(控件)`）
- 空白屏幕：`WidgetBlueprintLibrary.Create(pc, /Script/VOIDBREAKER.VB_CommonActivatableWidget, pc)`。它的 `WidgetTree` 没有根，**压栈之前**先放一个 `CanvasPanel` 当根。`bIsBackHandler` 本来就是 true（Esc 返回），`bNeedsMouseCursor` 要自己设成 true
- 压栈后下一拍才变成当前屏幕（`MenuStack:GetActiveWidget()`）。`DeactivateWidget()` 或 Esc 退回下面那一层。主菜单和暂停菜单上面都能用
- 控制器：主菜单里是 `PC_LimaMainMenuController_C`，统一用 `GameplayStatics.GetPlayerController(GI, 0)`
- 根控件的 Outer 是 GameInstance，**跨关卡不销毁**：换关前必须自己退出屏幕，否则会一直盖在新关卡上面。`menu.lua` 发现控制器换了就关

- **主菜单的"继续"被别的屏幕盖住时不会往下走**（2026-12-24 双开）：它先播一段动画，被盖住时动画不动，客户端一直停在主菜单，直到我们的屏幕退出才读档。要先退掉上面的屏幕，等 `WBP_PlayMenu_C` 成为当前控件再触发（`gameui.playMenu()`）
- Esc 实测：给测试窗口发真实按键消息，联机屏幕退一层，回到暂停菜单

## 2. 原版按钮

- 类 `/Game/ProjectLima/UI/CommonUI/Buttons/WBP_BasicButton.WBP_BasicButton_C`。文字：`b.ButtonText = FText(...)` 再 `b:PreConstruct(false)`。游戏把它放在 300×60 的 `SizeBox` 里，上下边距 4 和 2
- 红色样式：`b:SetStyle(/Game/ProjectLima/UI/CommonUI/Styles/BasicButton/UI_STY_BasicRedTintButton…_C)`
- 点击：hook `WBP_BasicButton_C:BP_OnClicked`，比较 `self` 的地址。hook 里只记下来，处理放到普通循环里（在蓝图 hook 里建控件会死锁）。`b:HandleButtonClicked()` 走完整条点击流程，测试用
- 插进游戏的菜单：主菜单屏幕 `WBP_LimaMainMenu_C.ParentStack` 的当前控件是 `WBP_PlayMenu_C`；暂停菜单是 `WBP_PauseMenu_Main_C.ParentStack` → `WBP_PauseMenu_C`。`VerticalBox_289` 只在暂停菜单里是变量，主菜单里读不到，所以从按钮往上找两层父控件
- 只能加到末尾，没有"插入"：把下面的控件连同它们的排版（边距、对齐、大小规则）记下来，再按顺序重新加一遍。加完以后游戏自己的按钮照常工作（实测"继续"）
- `HorizontalBox` 里 `f(...)` 返回多个值时放进表里会多出一个控件，按钮会被从自己的 `SizeBox` 里拆出来（宽度变回 300）

## 3. 画风

- 括号形边框：`T_UI_ButtonFrame_L` / `_R`，画法 Box，外侧边距 0.42，宽 106
- 细线框（HUD 左下角货币、弹药）：`/Game/ProjectLima/Textures/UI/Frames/T_UI_Frame_ThinRectangle`，Box，边距 0.3 / 0.9
- 网格背景：`WBP_GridFrame_01_C`；暂停菜单的压暗加模糊：`BackgroundBlur` 加半透明黑
- 字体：菜单 `Bender-Regular`（`BoldItalic` 标题、`Bold` 正文），HUD `FNT_RevxNeue`
- 颜色（线性）：HUD 淡黄 (0.85, 0.89, 0.66)，强调色柠檬绿 (0.58, 1, 0)
- 屏幕正中的通知：`BFL_StandardFunctions.CreateNotification_Main(FText, PC, 上下文)`（能调用，没有采用）

- 两个 mod（VBMP、VBTools）各有自己的 Lua 状态，但共用 `gameui.lua`：VBTools 把 `package.path` 里的 `VBTools` 换成 `VBMP` 再加一遍，控件名用不同的前缀

## 4. 倒地

- **游戏里没有任何躺倒、爬行、扶起的动画**。游侠只有站立、走、跑、下落、踉跄（`Stagger_Start` 0.63 秒、`Stagger_Loop` 2.0 秒、`Stagger_End` 0.8 秒）。做法：播踉跄动画，同时把整个模型向前放倒：`Roll = 80`、抬高 25、沿朝向后移 85（让身体中心留在玩家的位置）
- 自己的视角：
  - 镜头高度：`CH_LimaCharacter_C.CameraLagRoot` 的相对 Z（平时 50 = `StandingCameraZOffset`）。改 `MainRoot` 或 `StandingCameraZOffset` 没用，每一拍都会被写回去
  - 倾斜：`CameraAdditionalRoll`（度）
  - 蹲下时相对高度仍是 50，变的是胶囊半高（96 → 45），所以按"离地 60"来算，不能写死
- 禁用动作：`MASTER_CanJump?`、`MASTER_CanSprint?`、`MASTER_CanDash?`、`MASTER_CanGrapple?`、`MASTER_CanCrouch?`、`MASTER_CanMelee?`、`MASTER_CanUseAbility?`、`MASTER_CanUseGrenade?`、`MASTER_CanThrow?`，平时都是 true

- **打开背包或地图时 `PlayerController.Pawn` 不是玩家**：是关卡里的 `CH_MapViewCamera_C`（位置 Z = -120000），它的 `LimaCharacter` 指向玩家，玩家角色这时没有控制器。真实按键 I、M 都一样（双开实测）。`TransitionOutMap()` 把控制权还给角色；只对背包屏幕调用 `DeactivateWidget()` 不会还

## 5. 标记

- 鼠标中键没有被游戏占用（`IMC_Default` 55 个、`IMC_Weapons` 9 个绑定，`DefaultKeyMappings.Mappings` 里读到）；手柄按键全部占满
- `KismetSystemLibrary.LineTraceSingle(…, OutHit, …)` 的结果**会写回 Lua 表**：`ImpactPoint`、`Distance`、`bBlockingHit`；被打中的东西用 `hit.Component:Get():GetOwner()`
