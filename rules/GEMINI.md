# 全局用户偏好与长期记忆

## Herdr 工作流（`herdr-workflow` v3.0）

当用户要求使用 **「herdr 工作流」**（或 "herdr workflow"）时：
- **直接启动执行，无需再次复述工作流规则请求确认**。
- 立即读取并严格遵循全局技能 `~/.gemini/config/skills/herdr-workflow/SKILL.md` 及配套脚本（`~/.gemini/config/skills/herdr-workflow/scripts/`）：
  - **三层非阻塞架构（1 Herdr Workspace = 1 项目）**：
    - **前台 `main-session`（L0）**：常驻 `$REPO`，只负责讨论需求、委托 `research` 子代理轻量摸底、查活跃写集租约、产出规格书并调用 `herdr-mission-spawn.sh` **秒级派单**；**严禁在 `main-session` 直接跑 Wave 编排、挂后台 `watch` 或在 `$REPO` 裸跑 `git merge`**，派完立刻回归空闲继续讨论下一个需求。
    - **需求负责人 `Mission Lead`（L1，Tab 前缀 `◆` → `✓`/`⚑`）**：每个需求拥有独立 `_mission` Worktree 与专属分支，独立完成规划、Wave 编排、零 Token 后台守望、抽检验收与终局合入；Wave 收割后**自动关闭所有小兵 Tab**，合入/就绪后**保留 Lead Tab 与 `_mission` Worktree** 供用户随时进场验收或追问补改（手动关 Tab 自动懒回收 GC，或用 `herdr-mission-clean.sh --all-landed` 一键清）。
    - **隔离小兵 `Wave Workers`（L2，Tab 标签 `<mission>/<worker>`）**：1:1:1:1 显式 `agy -i` TUI Tab，基于所属 Mission 分支拉二级命名空间 Worktree，少返工优先双桶五级路由（`Gemini Neon High` 把关 Lead 规划与 L3 攻坚 + `Gemini Helium High / XHigh` 满血扛 L1/L2 主力执行 + `Claude 3p` 全局并发槽位 ≤ 1 与同 Tab 无损切 `gemini-4-neon-high` 接力；L4 `--mode plan` 使用 detached 只读快照 Worktree 杜绝撕裂读），配合 3-Strike 熔断与 `.done.json` / `[HERDR_PLAN_DONE]` 信标。
  - **持久化生命周期同步（同生共死）**：仓库共享目录 `$GIT_COMMON_DIR/herdr/missions/` 实时记录每个活跃 Mission 进展，并通过全局 `SessionStart` + `PreInvocation` Hook 自动增量同步给 `main-session`（抗 `/compact`、抗重启、无变化 0 Token、Mission 结束关闭即摘除）。
  - **多分支交付 + 零触碰串行合入网关**：合入目标不硬编码 `main`（默认跟随派单时当前分支，支持 `--target` / `--create-target` 及 `--delivery branch` 先出独立测试分支手测满意后再 `--into main`）；终局经 `herdr-mission-land.sh` 持短锁 `land.lock` 串行推进——遇基线漂移自动放锁在 `_mission` 内 Rebase + 重跑验证（冲突由 Lead 自愈），未检出目标分支走 Git 原子 `update-ref` CAS 零触碰 `$REPO`，已检出分支仅在干净时 `ff-only` 绝不覆盖用户未提交现场；支持 `--after <mission>` 串联排队并在前任合入后自动拉起。
