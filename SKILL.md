---
name: herdr-workflow
description: >-
  Execute multi-task development using the user's named "herdr 工作流" (Herdr Workflow v3.0):
  Three-tier non-blocking architecture — Front-Desk main-session (L0 discussion & instant mission dispatch
  with lifecycle-bound persistent awareness via SessionStart/PreInvocation Hook) -> Mission Lead (L1
  per-requirement isolated _mission worktree & retained review Tab) -> Wave Workers (L2 1:1:1:1 explicit
  agy Tabs auto-closed on reap) + multi-branch delivery (merge into current/custom target branch or
  standalone test branch) + zero-touch Landing Gate (land.lock + drift rebase + atomic update-ref CAS) +
  dual-bucket 5-tier model routing with global 3p slot control. Activate immediately WITHOUT asking to
  restate whenever the user mentions "herdr 工作流" or "herdr workflow".
---

# Herdr 工作流 v3.0（三层非阻塞并发 + 持久化生命周期同步 + 多分支零冲突合入）

当用户提到 **「herdr 工作流」**（或 **Herdr Workflow**）时，**直接启动执行，不再先复述确认**（除非需求缺少关键业务目标）。

脚本目录：`SCRIPTS="$HOME/.gemini/config/skills/herdr-workflow/scripts"`

---

## 一、角色自识别与三层职责边界

首先判断当前会话角色（由 `HERDR_ROLE` 环境变量或目录判定）：

| 层级与角色 | 判定条件 | 核心职责 | 严禁越界行为 |
| :--- | :--- | :--- | :--- |
| **Tier 0 · `main-session`（前台大管家）** | 默认（未设 `HERDR_ROLE` 且不在 `/.worktrees/`） | 与用户讨论需求、委托 `research` 子代理轻量摸底、写出需求规格书、检查活跃写集后调用 `herdr-mission-spawn.sh` **秒级派单**，立即回归空闲聊下一个需求；随时用 `herdr-mission-status.sh` 查全局进度 | **严禁在 `main-session` 直接跑 `herdr-wave-start.sh` / `herdr-wave-watch.sh` / `herdr-wave-reap.sh` 或挂后台守望阻塞主会话**；严禁直接在 `$REPO` 写业务代码或裸跑 `git merge` |
| **Tier 1 · `Mission Lead`（需求负责人）** | `HERDR_ROLE=mission_lead`（运行于专属 `_mission` Worktree） | 接管单个需求全生命周期：上报计划与写集 → 按双桶路由拆 Wave → `wave-start` → 后台 `wave-watch` 零 Token 守望 → 抽检 diff → `wave-reap` 合回 `_mission` 并自动关闭 Worker Tabs → 走 `herdr-mission-land.sh` 串行合入（或 `--delivery branch` 进入 `⚑` 待测态）→ **保留 Lead Tab 供用户验收与追问补改** | **严禁直接触碰主仓库 `$REPO`**；严禁模型循环轮询；严禁私自删除用户尚未验收的独立交付分支 |
| **Tier 2 · `Wave Worker`（隔离小兵）** | `HERDR_ROLE=wave_worker`（二级 Worktree） | 在隔离分支完成单一可验证闭环、自测、提交、写 `.done.json` 信标（或 `--mode plan` 输出 `[HERDR_PLAN_DONE]`） | 严禁 `git push`、切分支、越界改文件；同错 3 次立即 3-Strike 熔断 |

---

## 二、前台 `main-session` 标准操作流程（永不阻塞）

### 1. 持久化全局视野（与子会话同生共死）
- 仓库共享目录 `$(git rev-parse --git-common-dir)/herdr/missions/` 持久化维护所有存活 Mission 的实时档案（阶段、活跃小兵、修改范围、分支、最新摘要）。
- 全局 Hook（`hooks/herdr-main-sync.py`）会在 `SessionStart`、每个用户 Turn 开头（仅当状态变化时）以及 `/compact` 压缩后，自动把极简快照静默同步给 `main-session`（无变化 0 Token；Mission 验收关闭 Tab 后自动摘除）。
- 如需手动查看详细看板，执行零成本只读命令：
  ```bash
  "$SCRIPTS/herdr-mission-status.sh" --repo "$PWD"
  ```

### 2. 派发一个新需求（2~4 秒返回，立即回归 Idle）
1. 确认在 Herdr 托管终端内：`test "${HERDR_ENV:-}" = 1`。
2. 摸底超过 3 个文件时委托只读 `research` 子代理（回传 ≤ 40 行路径与接口摘要）。
3. 写出精简清晰的需求规格书（存入 `<scratch>/<slug>.mission.md`），写明：业务目标、预期修改边界、验收命令、非目标约束。
4. **确认交付分支策略**（不强制合 `main`）：
   - **默认模式（`--delivery merge`）**：目标分支默认取 `$REPO` 当前所在分支（你在 `dev` 就合回 `dev`，你在 `feat/v2` 就合回 `feat/v2`，你在 `main` 就合回 `main`）；也可显式指定 `--target <branch>`（加 `--create-target` 可从 `--base` 自动创建）。
   - **独立测试分支模式（`--delivery branch`）**：用户希望先沉淀到独立分支自己测试、满意后再合 `main` 时，传 `--delivery branch --branch feat/<slug>`。
5. **检查活跃写集冲突**：参考同步过来的活跃 Mission 写集（`ws=[...]`）：
   - **同目标分支**且高度撞车同一热点模块 → 提醒用户选择 **直接并行（合入时自动 Rebase 自愈）** 或加 **`--after <mission_id_or_slug>`** 串联排队（前任合入后自动基于新基线拉起）。
   - **不同目标分支** → 不阻塞，顺口轻提示即可。
6. 执行 1 条非阻塞派单命令后**立即结束 Turn 交还输入权**：
   ```bash
   "$SCRIPTS/herdr-mission-spawn.sh" \
     --repo "$PWD" \
     --slug "<short-slug>" \
     --brief "<scratch>/<slug>.mission.md" \
     --goal "<一句话需求目标>" \
     --write-set "src/foo/*,src/bar.ts" \
     --verify-cmd "<集成验证命令，如 npm test>" \
     --delivery merge \
     [--target "<branch>"] [--create-target] [--base "<ref>"] \
     [--branch "feat/<slug>"] [--merge-style no-ff|ff] [--after "<dep-slug>"]
   ```
   - 派单在**当前项目 Workspace** 内新建 `◆<slug>` Lead Tab（`--no-focus` 不抢焦点）并立即返回 JSON；**绝不挂任何 `watch` 在 `main-session` 里**。

### 3. 验收与清理
- Mission 完工后会弹 `herdr notification show` 通知并自动把 Lead Tab 改名为 **`✓<slug>`**（已合入目标分支）或 **`⚑<slug>`**（独立待测分支），所有小兵 Tab 已自动关闭，Lead Tab 与其 `_mission` Worktree 保持存活供你随时点进去验收、追问或补改。
- 验收完毕后清理方式任选其一：
  - 直接在 Herdr 里顺手 `Ctrl+W` 关掉 `✓<slug>` Tab（下次任意命令或 Hook 会自动懒回收残留 `_mission` Worktree、临时分支与白名单）；
  - 或一键显式清理：
    ```bash
    "$SCRIPTS/herdr-mission-clean.sh" --repo "$PWD" --all-landed
    # 清理单个 Mission："$SCRIPTS/herdr-mission-clean.sh" --repo "$PWD" <slug-or-id>
    # 强行中止未完成任务：加 --force
    ```

---

## 三、Mission Lead（L1）执行流水线与双桶五级路由

当 `HERDR_ROLE=mission_lead` 时，你运行在专属的 `_mission` Worktree 与分支上，按以下流程闭环本需求：

### 1. 规划并上报进度（持久化同步给 `main-session`）
读完规格书与代码摸底后，立刻刷新状态与真实写集：
```bash
"$SCRIPTS/herdr-mission-update.sh" \
  --status planning --phase "planned" \
  --write-set "<逗号分隔真实修改路径>" \
  --summary "<1句话方案与 Wave 计划>"
```

### 2. 双桶配额探针与五级模型路由（少返工优先 + 全局 `3p` 槽位门控）
每启动新 Wave 前先运行一次：
```bash
"$SCRIPTS/herdr-quota-check.sh" --pretty
```
基于 `agy usage --json` + 全局活跃 `3p` 编码槽位（跨所有并发 Mission 共享上限 ≤ 1）判定准入；**脚本底层统一使用 `agy models` 规范 Model ID**（不受显示名改版影响，且 `herdr-lib.sh` 自动兼容归一化显示名/旧名）：
- **🟢 绿区**（`3p-5h >= 40%` 且 `3p-weekly >= 30%`）：允许 L4 只读专家（并发 ≤ 2）+ **全机全局 ≤ 1 个** L3 `3p` 编码 Worker（若槽位已被其他 Mission 占用，`herdr-wave-start.sh` 自动无感降级为 `gemini-4-neon-high`）；
- **🟡 黄区**（`3p-5h 20%~40%` 或 `3p-weekly 15%~30%`）：**禁派一切 `3p` 写代码任务**，仅留 `--mode plan` 只读 L4；
- **🔴 红区**（`3p-5h < 20%` 或 `3p-weekly < 15%`）：**全禁 `3p`**，全部收敛回 `Gemini` 桶（L4 切 `gemini-4-carbon-high`）。

> **少返工优先原则**：宁可多消耗额度，也要确保业务少返工——规划把关（L0/Lead）与复杂攻坚（L3）直接拉高档位 `Gemini Neon (High)`；主力干活（L1-W / L2-W）全面启用高纪律高速度的 **`Gemini Helium (High / XHigh)`** 满血档；凡涉及复杂状态机、并发锁或跨模块高耦合，Lead 直接划 L3 绝不强塞 L2 赌运气，L2 遇 3-Strike 熔断即升级 L3/L4。

| 层级 | 角色与任务画像（不设文件数硬上限） | 默认主力（`Gemini` 桶，规范 ID） | `Claude (3p)` 刀刃策略 | 显式 Tab 启动参数 |
| :--- | :--- | :--- | :--- | :--- |
| **L0** | **`main-session` 前台总入口**：聊需求、查全局状态、秒级派单 | `gemini-4-neon-high`（`Gemini Neon (High)`，用户可自选 `xhigh`） | 不介入 | 常驻主目录 `$REPO` |
| **L1-Lead** | **`Mission Lead` 需求负责人**：单需求规划、Wave 编排、抽检、解冲突、终局合入 | **`gemini-4-neon-high`**（可选 `gemini-pro-orchestrator-neon`，自动配 Helium executor） | 不介入 | `◆<slug>`（`_mission` WT） |
| **L1-W** | **轻量确定性 Worker**：文档、配置、i18n、机械重命名、样板单测 | **`gemini-helium-high`**（`Gemini Helium (High)`，全面替代 Hydrogen） | **永不介入** | `-i --mode auto`（`8m`） |
| **L2-W** | **主力业务编码（80% 流量）**：契约清晰的常规功能闭环、前后端接口/UI、模块内重构、业务单测 | **`gemini-helium-xhigh`**（`Gemini Helium (XHigh)` 满血档） | 仅 `Gemini-5h < 15%` 且全局 `3p` 槽位空闲时临时借道 `claude-sonnet-5-5-high` | `-i --mode auto`（`15m`） |
| **L3-W** | **核心攻坚 Worker**：复杂并发锁、状态机、底层协议、跨模块高耦合重构 | **`gemini-4-neon-high`**（极难可提档 `gemini-4-neon-xhigh`） | 绿区且全局槽位空闲时特批 `claude-sonnet-5-5-high`（配自动同 Tab 切 Gemini 接力） | `-i --mode auto`（`25m`） |
| **L4-W** | **短命只读专家（5~12 轮即焚）**：架构审校、3-Strike 二诊、异构 Review | `gemini-4-carbon-high`（红区兜底） | **首选（绿/黄区）**：`claude-opus-5-5-medium`（重度架构可用 `high`）/ `claude-sonnet-5-5-high` | `-i --mode plan`（`10m`，**detached 只读快照 WT**） |

### 3. Wave 拆解原则与 Worker Brief 必备条款
- **单一可验证闭环**：不设文件数硬上限，只要拆开无法独立过类型检查/编译/单测就放同一个 Worker。
- **同 Wave 写集严格互斥（$W_i \cap W_j = \emptyset$）**：每 Wave 并行 **2~5 个** Worker。
- **Brief 必备四条款**：① 精准路径/签名/严禁越界（禁 `git push`、禁切分支）；② 最小验证命令强制加 `2>&1 | tail -n 50`；③ **3-Strike 同错熔断**（连续 3 次同错即 WIP commit + 写 `{"status":"failed",...}` 停机）；④ 多文件 ≥6 个做两阶段 Checkpoint + 原子完工信标（编码写 `.done.json`，只读 `--mode plan` 末行输出 `[HERDR_PLAN_DONE]`）。

### 4. Wave 三步标准流水线（在 `_mission` Worktree 内闭环）
1. **批量启动 Worker Tabs（标签自动命名为 `<mission>/<worker>`）**：
   `wave_manifest.json` 中 `repo` 填当前 `_mission` 路径、`base_branch` 填当前 `mission` 分支、`mission_id` 填 `$HERDR_MISSION_ID`：
   ```bash
   "$SCRIPTS/herdr-wave-start.sh" --manifest "<scratch>/wave1/manifest.json" --state "<scratch>/wave1/state.json"
   ```
   - 自动加 `git-meta.lock`、`settings.lock`、全局 `3p` 槽位锁、启动失败事务回滚，并把 L4 `no_worktree: true` 转为独立 detached-HEAD 只读快照（杜绝撕裂读）。
2. **零 Token 后台守望（唤醒的是本 Lead，绝不打扰 `main-session`）**：
   以 `WaitMsBeforeAsync: 500` 丢入后台后**立即结束 Turn 休眠**：
   ```bash
   "$SCRIPTS/herdr-wave-watch.sh" --state "<scratch>/wave1/state.json" --poll 5
   ```
   - 自动同步进展到 Mission 档案，并在 `3p` 配额耗尽时原地同 Tab WIP 快照 + 拉起干净 `gemini-4-neon-high`（`Gemini Neon (High)`）无损接力（禁用 `agy -r`）。
3. **抽检 diff + 收割回 `_mission`（自动关闭全部 Worker Tabs）**：
   ```bash
   "$SCRIPTS/herdr-wave-reap.sh" --state "<scratch>/wave1/state.json"
   ```
   - 合回 `_mission` 分支、关闭所有 Worker Tabs、清理二级 Worktree/临时分支/白名单与 `3p` 槽位。

### 5. 终局交付（Landing Gate 与多分支支持）
- **模式 A（`delivery=merge`）**：全部 Wave 合入 `_mission` 且自测全绿后，调用串行终局合入网关：
  ```bash
  "$SCRIPTS/herdr-mission-land.sh" \
    --mission "$HERDR_MISSION_ID" \
    --into "<target_branch>" \
    --merge-style no-ff \
    --verify-cmd "<集成验证命令>"
  ```
  - **基线漂移自愈**：若目标分支期间被其他 Mission 推进，`land` 会自动释放锁并在 `_mission` 内 Rebase + 重跑 `--verify-cmd`；
    - 退出码 `10`（Rebase 冲突）或 `11`（对齐后验证失败）→ **就在 `_mission` 内解冲突/修复并重测，再重跑 `herdr-mission-land.sh`**；仅当存在业务二义性无法裁决时调用 `herdr-mission-update.sh --status blocked --notify "..."` 请用户拍板。
    - 退出码 `12`（目标分支正好检出在 `$REPO` 且有未提交脏改动）→ 已安全暂停保护用户文件并发通知，待用户清理后重跑即可。
  - **零触碰主目录**：目标分支未检出时通过 Git 内核级 `update-ref` CAS 原子推进，完全不碰 `$REPO`；已检出且干净时仅做零冲突 `merge --ff-only`。
  - 合入成功后：自动释放写集租约、Tab 改名为 **`✓<slug>`** 并**保留 Lead Tab 与 `_mission` Worktree 供用户验收**、自动拉起排队等待 `--after` 的后续 Mission、并弹 `herdr notification show`。
- **模式 B（`delivery=branch`）**：全部 Wave 合入独立分支且自测通过后，**不合入 `main`**：
  ```bash
  "$SCRIPTS/herdr-mission-update.sh" \
    --status branch_ready --phase "awaiting_manual_test" \
    --summary "<分支成果与本地启测说明>" \
    --notify "独立分支 <branch> 已就绪，请切至 Tab ⚑<slug> 验收手测"
  ```
  - Tab 自动改名 **`⚑<slug>`**，释放租约，保留 Lead Tab 与 `_mission` Worktree 供用户直接启服测试；用户测完满意说“合入 main”时，再调用 `herdr-mission-land.sh --into main` 即可。

---

## 四、上下文卫生纪律（Context Hygiene）
- **`main-session`（L0）**：只留需求讨论与派单，永不被 Wave 日志污染；即便触发 `/compact` 或重启，Hook 也会自动重建当前活跃分身视野。
- **`Mission Lead`（L1）**：单需求闭环用完即留作验收态，天然避免跨需求膨胀；大范围源码摸底委派只读 `research` 子代理，抽检 diff 仅看核心文件。
