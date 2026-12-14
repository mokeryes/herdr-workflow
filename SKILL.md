---
name: herdr-workflow
description: >-
  Execute multi-task development using the user's named "herdr 工作流" (Herdr Workflow v2.3):
  Lightweight Main Session orchestrator + dual-bucket 5-tier routing (Gemini bulk throughput +
  Claude 3p razor-edge experts with quota gate & lossless Gemini failover) + explicit interactive
  `agy -i` TUI Tabs (`herdr agent start --kind agy`) in isolated 1:1:1:1 Branch/Worktree/Herdr-Tab/Agent
  slots so the user can switch Tabs and inspect live progress anytime + zero-token background watcher +
  automatic cleanup & settings.json scrubbing. Activate immediately WITHOUT asking to restate whenever
  the user mentions "herdr 工作流" or "herdr workflow".
---

# Herdr 工作流 v2.3（显式 `agy` Tab 可观测多 Agent Worktree 编排）

当用户提到 **「herdr 工作流」**（或 **Herdr Workflow**）时，**直接启动执行，不再先复述确认**（除非需求缺少关键业务目标）。

脚本目录：`SCRIPTS="$HOME/.gemini/config/skills/herdr-workflow/scripts"`

---

## 一、前置检查（零 Token 启动前检查）

1. **确认 Herdr 托管终端**：`test "${HERDR_ENV:-}" = 1`（读取 `$HERDR_WORKSPACE_ID`、`$HERDR_TAB_ID`、`$HERDR_PANE_ID`）。不在 Herdr 内则立即告知并停止。
2. **确认主仓库基线干净**：主分支无未整理的脏改动，作为本 Wave 所有 Worktree 的共同基线。
3. **双桶配额水位探针**：每次启动新 Wave 前先运行一次：
   ```bash
   "$SCRIPTS/herdr-quota-check.sh" --pretty
   ```
   基于 `agy usage --json` 精确字段判定 `Claude (3p)` 准入区：
   - **🟢 绿区**（`3p-5h >= 40%` 且 `3p-weekly >= 30%`）：允许 L4 只读专家（并发 ≤ 2）+ **每 Wave 最多特批 1 个** L3 写代码 Worker；
   - **🟡 黄区**（`3p-5h 20%~40%` 或 `3p-weekly 15%~30%`）：**禁派一切 `3p` 写代码任务**，仅留 `--mode plan` 纯只读 L4；
   - **🔴 红区**（`3p-5h < 20%` 或 `3p-weekly < 15%`）：**全禁 `3p`**，全部收敛回 `Gemini` 桶（L4 切回 `Gemini 4 Carbon (Medium)`）。

---

## 二、双桶五级模型路由（`Gemini` 扛吞吐 + `Claude` 做刀刃）

| 层级 | 角色与任务画像（**不设文件数硬上限**） | 默认主力（`Gemini` 桶） | `Claude (3p)` 刀刃策略 | 默认显式 Tab 启动参数（`agy -i`） |
| :--- | :--- | :--- | :--- | :--- |
| **L0** | **常驻主控**：拆解 Wave DAG、写精准 Brief、起守望脚本、抽检 diff、合并与收割；**禁写业务代码、禁模型轮询、禁亲自跑长联调** | `Gemini 4 Neon (Medium)` 或 `Orchestrator (Neon)` | 不介入 | 摸底 >3 文件委派内置只读 `research` 子代理 |
| **L1** | **轻量确定性 Worker**：文档、配置、i18n、机械重命名、样板单测、简单样式微调 | `Gemini 4 Hydrogen (Low / Medium)` | **永不介入** | `-i --mode auto`（守望超时 `6m`） |
| **L2** | **主力业务编码（80% 流量）**：常规功能闭环、跨层模块联动开发、接口迁移与重构 | **`Gemini 4 Neon (Medium)`**<br>*(低耦合纯局部 UI 可用 `Hydrogen (High)`)* | 常态不介入；仅 `Gemini-5h < 15%` 且 `3p` 绿区时临时单并发借道 `Claude Sonnet 5.5 (Medium)` | `-i --mode auto`（守望超时 `15m`） |
| **L3** | **核心攻坚 Worker**：复杂并发锁、状态机、跨端底层协议桥接、高耦合跨层重构 | **`Gemini 4 Neon (High)`** | 仅 **`3p` 绿区**特批，**每 Wave ≤ 1 个** `Claude Sonnet 5.5 (High)`（配自动同 Tab 显式 Gemini 接力） | `-i --mode auto`（守望超时 `25m`） |
| **L4** | **短命按需专家（5~12 轮即焚）**：① 顶层架构审校 ② Worker 3-Strike 失败二诊 ③ 核心合并前异构 Review | `Gemini 4 Carbon (Medium)`（`3p` 红区兜底） | **首选（绿/黄区）**：`Claude Opus 5.5 (Medium)` 或 `Claude Sonnet 5.5 (High)` | 强制只读：`-i --mode plan`（守望超时 `10m`） |

---

## 三、任务粒度边界与防膨胀四道护栏

### 1. 拆解 3 原则（彻底废除“文件数硬上限”）
1. **单一可验证闭环（Single Verifiable Slice）**：无论涉及 1 个还是 15+ 个关联文件，只要拆开会导致任一分支无法独立过类型检查、编译或对应单测，**必须合并在同一个 Worker 内完成**。
2. **并行写集严格互斥（$W_i \cap W_j = \emptyset$）**：同一 Wave 内各 Worker 修改文件严禁重叠；高频公共注册文件采用“前置建骨架”或“留最后 2 行由主控合并挂接”。每 Wave 并行 **2~5 个** Worker。
3. **验收收敛判据**：单个 Worker 的验收应能用 **1~2 条目标测试/构建命令**闭环（若需 4~5 套互不相干子系统的测试，说明混杂了多需求，应拆）。

### 2. 标准 Worker Brief 必备条款（防 300K 巨石自旋）
主控将每个子任务的完整说明写入 `<scratch>/<slug>.brief.md`，必须明确包含：
1. **精准上下文**：涉及文件路径、核心接口签名/约束、严禁越界修改范围（禁止 `git push`、禁止切换分支）。
2. **最小验证命令 + 输出截断**：编译/单测/日志命令强制加 `2>&1 | tail -n 50` 或定向过滤，严禁把几千行构建刷屏灌进上下文。
3. **3-Strike 同错自旋熔断律**：同一编译/类型/测试报错连续尝试修复 **3 次** 仍未通过时，**严禁第 4 次盲目打补丁**！立即 `git add -A && git commit --no-verify -m "wip: blocked after 3 strikes"` 保护现场，向 `<scratch>/<slug>.done.json` 写入 `{"status":"failed","error":"...","attempts":[...]}` 后停止，交主控升档会诊。
4. **多文件两阶段 Checkpoint**：预计修改 ≥ 6 个文件的跨层重构，要求先在底层契约编译通过时本地 `commit` 一次（Milestone A），调用方迁移与单测全绿后再二次 `commit`（Milestone B）。
5. **原子完工信标（最后一步）**：
   - 编码任务（`--mode auto`）：所有开发、自测、`git commit` 完成且 `git status -s` 干净后，原子写入 `<scratch>/<slug>.done.json`（字段：`status` `"ok"|"failed"`, `sha`, `files_changed`, `test_cmd`, `summary` ≤ 10 行）。
   - 只读审查任务（`--mode plan`）：直接在 TUI 对话中输出完整结构化 Markdown 报告，并在末尾单独一行输出 `[HERDR_PLAN_DONE]`（由守望脚本自动抓取至 `<scratch>/<slug>.result.json`）。

---

## 四、标准化执行流水线（3 条命令跑完全批次）

### Step 1：单命令批量启动显式 `agy` Tab（`herdr-wave-start.sh`）
主控写好 `<scratch>/wave_manifest.json`（含 `repo`, `base_branch`, `scratch_dir`, `tasks[]`）后，1 条命令完成整批 `1 Branch + 1 Worktree + 1 Herdr Tab (--no-focus) + 1 显式 agy TUI Agent` 启动：
```bash
"$SCRIPTS/herdr-wave-start.sh" --manifest "<scratch>/wave_manifest.json" --state "<scratch>/wave_state.json"
```
- **全系默认 `launch_mode: "interactive"`（显式 `agy -i` TUI Tab）**：通过 `herdr agent start w-<slug> --kind agy --pane <pane_id>` 启动真实交互式 `agy` TUI——Herdr 标签栏实时呈现 `working` / `blocked` / `done` / `idle` 状态角标，用户可随时切到任意 Tab 观察完整执行过程或直接人工介入；`launch_mode: "headless"`（`agy -p`）仅保留作特殊静默批处理可选覆盖项。
- **零弹窗预信任机制**：创建 `.worktrees/<repo>/<slug>` 时自动将其预写入 `~/.gemini/antigravity-cli/settings.json` 的 `trustedWorkspaces`，彻底消除启动时的 `Do you trust the contents of this project?` 阻塞（同时保留精确字面量兜底解锁，收割时自动清理白名单）。

### Step 2：零 Token 后台守望 + 同 Tab 显式 `3p -> Gemini` 无损接力（`herdr-wave-watch.sh`）
立即以后台异步方式启动单一守望任务（`WaitMsBeforeAsync: 500`），**主控随即结束当前 Turn 休眠等待系统唤醒（0 轮询 Token）**：
```bash
"$SCRIPTS/herdr-wave-watch.sh" --state "<scratch>/wave_state.json" --poll 5
```
- **无焦点干扰巡检**：后台通过 `herdr agent get/read` 读取状态与 `.done.json` 信标，**绝不抢夺用户当前焦点**，也不会因用户切 Tab 查看而误判。内置画面哈希对比（默认连续 30s 静止才判 `stalled`），防止 Worker 内部运行异步测试/子代理时触发假空闲误报，同时强制执行单 Worker 超时门控。
- **全批完工 / 任一 `blocked` / `failed` / `stalled` / `timeout`** 时自动退出并一次性打印极简摘要（每个 Worker 的 `status + tab_id + SHA + git diff --stat + done.json`）。完工后在执行 Step 3 收割前，各 Tab 内的 `agy` TUI 保持常驻供随时翻阅。
- **内置同 Tab 显式 `3p` 配额耗尽无损 Failover SOP**（检测到 429 / quota exhausted / `3p <= 2%` 自动原地触发，**严禁 `agy -r` 跨模型家族续接**）：
  1. 原 Worktree 执行 `git add -A && git commit --allow-empty --no-verify -m "wip(failover): snapshot"` 固化全量半成品现场（含新建文件）；
  2. 在**同一个 Herdr Tab / Pane** 内退出卡住的 `3p` 会话，原地拉起全新干净的显式 `Gemini 4 Neon (High)` 交互式 `agy` TUI，仅读 `原 Brief + git diff <BASE_SHA>` 补齐剩余代码并自测；
  3. 测试全绿后 `git reset --soft <BASE_SHA>` 收敛为规范提交并写入 `.done.json`。

### Step 3：轻量验收 + 一键合并与原子收割（`herdr-wave-reap.sh`）
1. 主控先读守望汇总的 `--stat` 与 `done.json`，仅对核心逻辑文件按需抽检 `git diff <base>..feat/<slug> -- <file>`（**严禁把数千行全量 diff 倒进主控上下文**；重大高危改动可起一个 L4 `--mode plan` 显式 Tab 专家做异构审查）。
2. 验收通过后 1 条命令完成全批收割（合并 + 关 Tab + 移 Worktree + 删分支 + **自动清除 `~/.gemini/antigravity-cli/settings.json` 中已销毁的 `.worktrees/` 残留白名单**）：
   ```bash
   "$SCRIPTS/herdr-wave-reap.sh" --state "<scratch>/wave_state.json"
   # 若需合并代码但保留各显式 agy Tab 供继续翻看对话：加 --keep-tabs
   # 若只需合并部分分支：加 --slugs slug1,slug2
   # 若需丢弃回滚失败分支（或清理此前 --keep-tabs 保留的现场）：加 --slugs slug1 --no-merge
   ```
   合并冲突时脚本自动 `git merge --abort` 并保留对应 Tab 与 Worktree 不做破坏性清理。

---

## 五、主控上下文卫生纪律（Context Hygiene）

- **常态目标水位**：**30K ~ 60K**（大范围源码摸底必须委派内置只读 `research` 子代理，只回传 ≤ 40 行路径与接口摘要）。
- **Wave 级压缩**：每个 Wave 全部合并清理完毕后，若主控上下文 **> 80K**，主动提示/执行 `/compact`。
- **Milestone 级兜底换届**：仅当主控上下文突破 **150K** 且处于 Wave 干净收尾边界时，写出精简交接单 `HANDOFF.md`（≤ 80 行：已完成 commit、剩余 DAG、关键约束），由新主控接棒。
